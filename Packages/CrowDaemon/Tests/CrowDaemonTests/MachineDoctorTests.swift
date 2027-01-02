import CrowCore
import CrowEngine
import CrowIPC
import CrowPersistence
import Foundation
import Testing
@testable import CrowDaemon

/// `crow machine doctor`, against an in-memory config, a scripted Corveil and
/// Tailscale, and clones the test lists. Nothing runs a process, reads a vault
/// or reaches the network.
@Suite("Machine doctor")
struct MachineDoctorTests {
    typealias Box = MachineHeartbeatServiceTests.Box
    typealias Transport = MachineHeartbeatServiceTests.Transport
    typealias Status = MachineHeartbeatService.DestinationStatus

    static let key = "sk-citadel-TESTTESTTEST-D"
    static let reference = "op://Vault/corveil/key"
    static let t0 = MachineHeartbeatServiceTests.t0
    static let devRoot = "/dev root"
    static let gateway = "https://corveil.example (Acme)"

    /// A tailnet address that passes HTTPS on to crowd's port.
    static let served = """
    {"TCP":{"443":{"HTTPS":true}},"Web":{"mini.tail.example:443":{"Handlers":{"/":{"Proxy":"http://127.0.0.1:8787"}}}}}
    """

    struct Fixture {
        let config: Box<AppConfig>
        let identity: MachineIdentityStore
        let transport: Transport
        var host: MachineDoctorHost

        func checks(_ workspace: String? = nil) async throws -> [MachineDoctorCheck] {
            try await MachineDoctor(
                devRoot: MachineDoctorTests.devRoot, identity: identity, httpPort: 8787,
                host: host).run(workspace: workspace)
        }

        func checks(_ area: MachineDoctorCheck.Area) async throws -> [MachineDoctorCheck] {
            try await checks().filter { $0.area == area }
        }
    }

    static func clone(_ slug: String, usable: Bool = true, folder: String? = nil) -> StartWorkClone {
        let name = folder ?? (slug as NSString).lastPathComponent
        return StartWorkClone(
            name: name, path: "\(devRoot)/Acme/\(name)", remote: .init(host: "github.com", slug: slug),
            found: usable ? .inFolder : .unreadable(worktrees: ["\(devRoot)/Acme/\(name)-7-fix"]))
    }

    static func ready() -> AgentRuntimeStatus {
        AgentRuntimeStatus(
            bundle: .init(present: true, harnesses: ["claude"]), node: .init(found: true, ok: true),
            claude: .init(found: true, ok: true))
    }

    /// This machine is mini.tail.example, and `serve` is what it serves.
    static func tailscale(_ serve: String, state: String = "Running", dnsName: String = "mini.tail.example.") -> TailscaleCLI {
        TailscaleCLI(
            status: { .success(Data(#"{"BackendState":"\#(state)","Self":{"ID":"n1","DNSName":"\#(dnsName)"}}"#.utf8)) },
            serveStatus: { .success(Data(serve.utf8)) })
    }

    static func tailscale(failing: TailscaleCLI.Failure) -> TailscaleCLI {
        TailscaleCLI(status: { .failure(failing) }, serveStatus: { .failure(failing) })
    }

    /// A machine with everything in place: Acme, one repo, cloned.
    func fixture(answers: [Transport.Answer] = [.status(200, #"{"user_id":"u"}"#)]) throws -> Fixture {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("machine-doctor-\(UUID().uuidString)").appendingPathComponent("machine.json")
        let identity = MachineIdentityStore(url: url, platformUUID: { "TEST-PLATFORM-UUID" }, log: { _ in })
        try identity.setDispatch(MachineDispatchSettings(enabled: true, workspaces: ["Acme"], kinds: [.review, .work]))
        var config = AppConfig()
        config.workspaces = [WorkspaceInfo(
            name: "Acme", alwaysInclude: ["acme/widgets"], uploadSessionLogs: true,
            gateway: WorkspaceGateway(
                baseURL: "https://corveil.example", customHeaders: ["x-citadel-api-key": Self.reference]))]
        config.sdkRuntime = SDKRuntimeSettings(enabled: true, byKind: ["work": .sdk])
        config.webAuth = WebAuthConfig(hashB64: "aA==", saltB64: "aA==", iterations: 1)
        try ExperimentFlags.startTrial(.machinesIdentity, now: Self.t0, in: &config)
        try ExperimentFlags.startTrial(.machinesDispatch, now: Self.t0, in: &config)
        let box = Box(config)
        let transport = Transport(answers)
        return Fixture(config: box, identity: identity, transport: transport, host: MachineDoctorHost(
            loadConfig: { box.value }, resolveSecret: { $0 == Self.reference ? Self.key : nil }, transport: transport,
            build: { "1.2.3+abc1234" }, update: { nil },
            heartbeats: {
                [Status(baseURL: "https://corveil.example", workspaces: ["Acme"],
                        lastOKAt: Self.t0.addingTimeInterval(-12))]
            },
            runtime: { Self.ready() }, clones: { _ in [Self.clone("acme/widgets")] }, folderExists: { _ in true },
            installedAgents: { [.claudeCode, .codex, .antigravity] }, tailscale: Self.tailscale(Self.served), now: { Self.t0 }))
    }

    // MARK: The whole run

    @Test func aMachineWithEverythingInPlaceHasNothingToFix() async throws {
        let f = try fixture()
        let checks = try await f.checks()
        #expect(checks.allSatisfy { $0.status == .ok && $0.fix == nil }, "\(checks)")
        #expect(checks.map(\.area) == [
            .build, .heartbeat, .dispatch, .key, .agent, .sdkRuntime, .workspace, .clone, .tailscale,
        ])
        // The one request is a read, sent with the key the reference holds.
        #expect(f.transport.requests.map { $0.url?.path } == ["/api/auth/whoami"])
        #expect(f.transport.requests.first?.httpMethod == "GET")
        #expect(f.transport.requests.first?.value(forHTTPHeaderField: "Authorization") == "Bearer \(Self.key)")
    }

    @Test func everyProblemComesWithAFix() async throws {
        var f = try fixture(answers: [.failure(.timedOut)])
        f.config.value = AppConfig(workspaces: [WorkspaceInfo(name: "Acme")])
        f.host.build = { nil }
        f.host.folderExists = { _ in false }
        f.host.tailscale = Self.tailscale(failing: .notInstalled)
        let problems = try await f.checks().filter { $0.status != .ok }
        #expect(Set(problems.map(\.area)) == [.build, .heartbeat, .dispatch, .sdkRuntime, .workspace, .tailscale])
        #expect(problems.allSatisfy { $0.fix?.isEmpty == false }, "\(problems)")
    }

    @Test func anUnreadableConfigIsTheOnlyFinding() async throws {
        var f = try fixture()
        f.host.loadConfig = { nil }
        let checks = try await f.checks()
        #expect(checks.map(\.area) == [.config])
        #expect(checks.first?.status == .fail)
    }

    @Test func theRPCCountsProblemsAndRefusesAnUnknownWorkspace() async throws {
        var f = try fixture()
        f.host.tailscale = Self.tailscale(failing: .notInstalled)
        f.host.heartbeats = { [] }
        let handlers = makeMachineDoctorHandlers(doctor: MachineDoctor(
            devRoot: Self.devRoot, identity: f.identity, httpPort: 8787, host: f.host))
        let out = try await handlers["machine-doctor"]!(["workspace": .string("acme")])
        #expect(out["ok"] == .bool(false))
        #expect(out["failures"] == .int(1))
        #expect(out["warnings"] == .int(1))
        await #expect(throws: (any Error).self) {
            _ = try await handlers["machine-doctor"]!(["workspace": .string("Nope")])
        }
        await #expect(throws: (any Error).self) {
            _ = try await handlers["machine-doctor"]!(["workspace": .int(3)])
        }
    }

    // MARK: Secrets

    @Test func noKeyOrReferenceIsInTheOutput() async throws {
        // A server that echoes the key, and a base URL that carries a sign-in.
        for (status, type) in [(401, "authentication_error"), (500, "internal_error")] {
            let f = try fixture(answers: [
                .status(status, #"{"error":{"message":"bad key \#(Self.key)","type":"\#(type)"}}"#),
            ])
            f.config.value.workspaces[0].gateway?.baseURL = "https://me:hunter2@corveil.example"
            let text = "\(try await f.checks().map(\.json))"
            #expect(text.contains("[redacted]"))
            for secret in [Self.key, Self.reference, "hunter2"] { #expect(!text.contains(secret), "\(secret)") }
        }
    }

    // MARK: Build

    @Test func aBuildBehindMainSaysHowToUpdate() async throws {
        var f = try fixture()
        f.host.update = {
            VersionUpdateStatus(state: .behind, localVersion: "1.2.3", localSha: "abc1234", buildDate: "",
                                behindBy: 3, updateCommand: "make install")
        }
        let check = try #require(try await f.checks(.build).first)
        #expect(check.status == .warn)
        #expect(check.text.contains("3 commits behind main"))
        #expect(check.fix?.contains("make install") == true)
    }

    // MARK: Heartbeat and opt-in

    @Test func aHeartbeatPausedByCorveilNamesTheSwitchThatIsOff() async throws {
        var f = try fixture()
        f.host.heartbeats = {
            [Status(baseURL: "https://corveil.example", workspaces: ["Acme"], paused: "feature_disabled")]
        }
        let check = try #require(try await f.checks(.heartbeat).first)
        #expect(check.status == .fail)
        #expect(check.subject == Self.gateway)
        #expect(check.text.contains("crow_machines"))
        #expect(check.fix?.contains("crow_machines") == true)
    }

    @Test func aFailingHeartbeatAndOneNotSentYetAreTold() async throws {
        var f = try fixture()
        f.host.heartbeats = {
            [Status(baseURL: "https://corveil.example", workspaces: ["Acme"], lastError: "HTTP 500", consecutiveFailures: 2),
             Status(baseURL: "https://other.example", workspaces: ["Beta"])]
        }
        try f.identity.setDispatch(MachineDispatchSettings(enabled: true, workspaces: ["Acme", "Beta"], kinds: [.review]))
        #expect(try await f.checks(.heartbeat).map(\.status) == [.fail, .warn])
    }

    @Test func anOldHeartbeatWithNoFailureIsTold() async throws {
        var f = try fixture()
        for (age, status) in [(150.0, MachineDoctorCheck.Status.ok), (151, .warn)] {
            f.host.heartbeats = {
                [Status(baseURL: "https://corveil.example", workspaces: ["Acme"], lastOKAt: Self.t0.addingTimeInterval(-age))]
            }
            #expect(try await f.checks(.heartbeat).map(\.status) == [status])
        }
    }

    @Test func eachSwitchThatIsOffHereNamesItsOwnCommand() async throws {
        let f = try fixture()
        ExperimentFlags.turnOff(.machinesDispatch, in: &f.config.value)
        #expect(try await f.checks(.dispatch).first?.fix == "crow flag on machines.dispatch")
        ExperimentFlags.turnOff(.machinesIdentity, in: &f.config.value)
        #expect(try await f.checks(.heartbeat).first?.fix == "crow flag on machines.identity")
    }

    @Test func aMachineThatNeverOptedInIsToldHow() async throws {
        let f = try fixture()
        try f.identity.setDispatch(MachineDispatchSettings(enabled: false, workspaces: [], kinds: []))
        let check = try #require(try await f.checks(.dispatch).first)
        #expect(check.status == .fail)
        #expect(check.fix == "crow machine dispatch enable --workspaces Acme --kinds work,review")
    }

    /// `disable` keeps the allowlist, so turning it on again must not let in
    /// a workspace the operator had left out.
    @Test func turningDispatchOnAgainKeepsTheSavedAllowlist() async throws {
        let f = try fixture()
        f.config.value.workspaces.append(WorkspaceInfo(name: "Secret", uploadSessionLogs: true))
        // "Gone" was removed from the config, and `enable` would refuse its name.
        try f.identity.setDispatch(MachineDispatchSettings(enabled: false, workspaces: ["Acme", "Gone"], kinds: [.review]))
        #expect(try await f.checks(.dispatch).first?.fix == "crow machine dispatch enable --workspaces Acme --kinds review")
        let asked = try #require(try await f.checks("Acme").first { $0.area == .dispatch })
        #expect(asked.fix == "crow machine dispatch enable --workspaces Acme --kinds review")
    }

    @Test func aWorkspaceDispatchIsNotOnForSaysSoWhenAsked() async throws {
        let f = try fixture()
        f.config.value.workspaces.append(WorkspaceInfo(name: "Beta"))
        let check = try #require(try await f.checks("Beta").first { $0.area == .dispatch })
        #expect(check.status == .fail)
        #expect(check.fix == "crow machine dispatch enable --workspaces Acme,Beta --kinds review,work")
        // While dispatch is off too, asking about Beta adds it to what was saved.
        try f.identity.setDispatch(MachineDispatchSettings(enabled: false, workspaces: ["Acme"], kinds: [.review]))
        let disabled = try #require(try await f.checks("Beta").first { $0.area == .dispatch })
        #expect(disabled.fix == "crow machine dispatch enable --workspaces Acme,Beta --kinds review")
        // Acme's gateway isn't asked about Beta.
        #expect(f.transport.requests.isEmpty)
    }

    // MARK: Keys

    /// A locked key or silent heartbeat of a workspace dispatch isn't on for
    /// stops no run, so it isn't asked about.
    @Test func onlyTheGatewaysOfTheCheckedWorkspacesAreAsked() async throws {
        var f = try fixture()
        f.config.value.workspaces.append(WorkspaceInfo(
            name: "Beta", uploadSessionLogs: true, gateway: WorkspaceGateway(
                baseURL: "https://other.example", customHeaders: ["x-citadel-api-key": "op://Vault/locked/key"])))
        f.host.heartbeats = {
            [Status(baseURL: "https://corveil.example", workspaces: ["Acme"], lastOKAt: Self.t0),
             Status(baseURL: "https://other.example", workspaces: ["Beta"], lastError: "HTTP 500", consecutiveFailures: 2)]
        }
        let checks = try await f.checks()
        #expect(checks.allSatisfy { $0.status == .ok }, "\(checks)")
        #expect(try await f.checks("Beta").contains { $0.area == .key && $0.status == .fail })
    }

    @Test func aKeyThatCantBeReadAsksNobody() async throws {
        var f = try fixture()
        f.host.resolveSecret = { _ in nil }
        let locked = try #require(try await f.checks(.key).first)
        #expect(locked.status == .fail)
        #expect(locked.fix?.contains("1Password") == true)
        f.config.value.workspaces[0].gateway?.customHeaders = ["x-other": "1"]
        let none = try #require(try await f.checks(.key).first)
        #expect(none.text.contains("x-citadel-api-key"))
        #expect(f.transport.requests.isEmpty)
    }

    @Test func aRefusedKeyAndASilentCorveilGetDifferentFixes() async throws {
        let refused = try #require(try await fixture(answers: [.status(401, "{}")]).checks(.key).first)
        #expect(refused.status == .fail)
        #expect(refused.fix?.contains("Settings → Workspaces → Acme") == true)
        let silent = try #require(try await fixture(answers: [.failure(.cannotFindHost)]).checks(.key).first)
        #expect(silent.text.contains("host not found"))
        #expect(silent.fix?.contains("crow gateway get --workspace Acme") == true)
        // ADR 0057: the key dispatch uses is the one that is checked.
        let org = "3f2b8c1e-0000-4000-8000-00000000000a"
        func machine(
            _ key: String, org confirmed: String? = org, _ answer: Transport.Answer
        ) async throws -> (MachineDoctorCheck, Transport) {
            let f = try fixture(answers: [answer])
            f.config.value.workspaces[0].gateway?.machineKey = key
            f.config.value.workspaces[0].gateway?.machineKeyOrg = confirmed
            return (try #require(try await f.checks(.key).first), f.transport)
        }
        let machineKey = "crv_machine_" + String(repeating: "0f", count: 24)
        let whoami = #"{"user_id":"u","org_id":"\#(org)","org_name":"Acme Org"}"#
        let (good, asked) = try await machine(machineKey, .status(200, whoami))
        #expect(good.status == .ok && good.text.contains("machine key"))
        #expect(asked.requests.map { $0.value(forHTTPHeaderField: "Authorization") } == ["Bearer \(machineKey)"])
        let (old, _) = try await machine(machineKey, .status(401, "{}"))
        #expect(old.status == .fail && old.text.contains("refused the machine key") && !old.text.contains(machineKey))
        #expect(old.fix == "crow gateway machine-key set --workspace Acme")
        let (other, _) = try await machine(machineKey, org: "3f2b8c1e-0000-4000-8000-00000000000b", .status(200, whoami))
        #expect(other.status == .fail && other.text.contains("another Corveil org"))
        #expect(other.fix == "crow gateway machine-key set --workspace Acme")
        let (unknown, _) = try await machine(machineKey, org: nil, .status(200, whoami))
        #expect(unknown.status == .fail && unknown.text.contains("org Acme Org (\(org))"))
        #expect(unknown.fix == "crow gateway machine-key confirm-org --workspace \"Acme\" --org \(org)")
        for unusable in ["crv_machine_short", "op://Vault/locked/key"] {
            let (bad, transport) = try await machine(unusable, .status(200, #"{"user_id":"u"}"#))
            #expect(bad.status == .fail && bad.text.contains("machine key"))
            #expect(transport.requests.isEmpty)
        }

        // The poller takes no run while it doesn't know whose the key is.
        let nobody = try #require(try await fixture(answers: [.status(200, "{}")]).checks(.key).first)
        #expect(nobody.status == .fail && nobody.text.contains("whose the key is"))
    }

    // MARK: SDK runtime

    /// Claude Code can't start: Node is missing.
    static func noNode() -> AgentRuntimeStatus {
        var status = ready()
        status.node = .init(found: false, ok: false, problem: "Node.js was not found.")
        return status
    }

    /// `fail` only when nothing this machine takes can start.
    @Test func theSDKRuntimeIsJudgedByTheWorkThisMachineTakes() async throws {
        typealias Case = (kinds: [MachineDispatchMode], sdk: [String: AgentRuntime], coding: AgentKind, status: MachineDoctorCheck.Status)
        let cases: [Case] = [
            // On for work sessions, which it takes: nothing starts.
            ([.work], ["work": .sdk], .claudeCode, .fail),
            ([.explore], ["work": .sdk], .claudeCode, .fail),
            // Its reviews still start, in a terminal.
            ([.work, .review], ["work": .sdk], .claudeCode, .warn),
            // Codex works on an issue in a terminal; a task without one needs Claude Code.
            ([.work], ["work": .sdk], .codex, .warn),
            ([.explore], ["work": .sdk], .codex, .ok),
            // Reviews and Managers have a runtime of their own.
            ([.review], ["work": .sdk], .claudeCode, .ok),
            ([.manager], ["work": .sdk], .claudeCode, .ok),
            ([.review], ["review": .sdk], .claudeCode, .fail),
            ([.manager], ["manager": .sdk], .claudeCode, .fail),
            ([.review, .manager], ["manager": .sdk], .claudeCode, .warn),
            // Off for work sessions: only a task without a ticket is refused.
            ([.work], [:], .claudeCode, .warn),
            ([.review, .manager, .explore], [:], .claudeCode, .ok),
        ]
        var f = try fixture()
        f.host.runtime = { Self.noNode() }
        for c in cases {
            try f.identity.setDispatch(MachineDispatchSettings(enabled: true, workspaces: ["Acme"], kinds: c.kinds))
            f.config.value.sdkRuntime = SDKRuntimeSettings(enabled: true, byKind: c.sdk)
            f.config.value.agentsByKind = ["work": c.coding]
            #expect(try await f.checks(.sdkRuntime).map(\.status) == [c.status], "\(c)")
        }
    }

    @Test func theSDKRuntimeSaysWhatItStopsAndHowToFixIt() async throws {
        var f = try fixture()
        f.host.runtime = { Self.noNode() }
        let broken = try #require(try await f.checks(.sdkRuntime).first)
        #expect(broken.text == "it can't start Claude Code here, which stops work on an issue, tasks without a ticket: Node.js was not found.")
        f.config.value.sdkRuntime.enabled = false
        let off = try #require(try await f.checks(.sdkRuntime).first)
        #expect(off.text.contains("tasks without a ticket are refused"))
        #expect(off.fix == "crow agents set --sdk-runtime true --work-runtime sdk")
        // A crowd with no host check says so, and doesn't call it broken.
        f.config.value.sdkRuntime.enabled = true
        f.host.runtime = { nil }
        #expect(try await f.checks(.sdkRuntime).map(\.status) == [.warn])
    }

    /// An agent that isn't installed stops its own work, in a terminal too.
    @Test func anAgentThatIsntInstalledIsJudgedByTheWorkItWouldDo() async throws {
        var f = try fixture()
        f.config.value.agentsByKind = ["work": .codex]
        f.config.value.sdkRuntime = SDKRuntimeSettings()
        f.host.installedAgents = { [.claudeCode] }
        let row = try #require(try await f.checks(.agent).first)
        #expect(row.status == .warn)
        #expect(row.text == "codex wasn't installed here when crowd started, which stops work on an issue")
        try f.identity.setDispatch(MachineDispatchSettings(enabled: true, workspaces: ["Acme"], kinds: [.explore]))
        #expect(try await f.checks(.agent).map(\.status) == [.fail])
        // Together with the runtime being off, nothing of `work` starts.
        try f.identity.setDispatch(MachineDispatchSettings(enabled: true, workspaces: ["Acme"], kinds: [.work]))
        #expect(try await f.checks().filter { $0.area == .agent || $0.area == .sdkRuntime }.map(\.status) == [.fail, .fail])
        // A missing Claude Code stops the task without a ticket, once.
        f.config.value.sdkRuntime = SDKRuntimeSettings(enabled: true, byKind: ["work": .sdk])
        f.host.installedAgents = { [.codex] }
        let rows = try await f.checks().filter { $0.area == .agent || $0.area == .sdkRuntime }
        #expect(rows.map(\.status) == [.warn, .ok])
        #expect(rows.first?.fix == "Install it and restart crowd")
    }

    /// What the doctor calls fine for a review-only machine, the policy starts.
    @Test func aReviewOnlyMachineWithoutNodePassesAsThePolicyDoes() async throws {
        var f = try fixture()
        f.host.runtime = { Self.noNode() }
        let settings = MachineDispatchSettings(enabled: true, workspaces: ["Acme"], kinds: [.review])
        try f.identity.setDispatch(settings)
        #expect(try await f.checks().allSatisfy { $0.status == .ok })
        let run = CrowSessionRun(
            id: "0b5c6a52-5f0e-4a43-9a51-6f1f0c2d9e10", kind: CrowSessionRun.kind, status: "queued", attempts: 0,
            workspace: "Acme", mode: "review", prURL: "https://github.com/acme/widgets/pull/3")
        let refusal = policyRefusalHere(
            run, settings: settings, machineID: "m",
            destination: .init(id: "d", baseURL: "https://corveil.example", key: Self.key, keyKind: .gateway, workspaces: ["Acme"]),
            config: f.config.value, placement: DispatchPlacement(workspaceForIssue: { _ in nil }, hasClone: { _, _ in false }),
            installedAgents: [], startsLastHour: 0)
        #expect(refusal == nil)
    }

    /// `start-work` refuses Antigravity behind a gateway, which every
    /// workspace a run reaches has.
    @Test func aCodingAgentTheGatewayCantRouteIsTold() async throws {
        let f = try fixture()
        f.config.value.agentsByKind = ["work": .antigravity]
        let row = try #require(try await f.checks(.workspace).first)
        #expect(row.status == .warn && row.text.contains("work on an issue for it is refused"))
        #expect(row.fix?.contains("crow agents set --work claude-code") == true)
        try f.identity.setDispatch(MachineDispatchSettings(enabled: true, workspaces: ["Acme"], kinds: [.explore]))
        #expect(try await f.checks(.workspace).map(\.status) == [.fail])
        try f.identity.setDispatch(MachineDispatchSettings(enabled: true, workspaces: ["Acme"], kinds: [.review]))
        #expect(try await f.checks(.workspace).map(\.status) == [.ok])
    }

    // MARK: Workspaces and clones

    @Test func aWorkspaceSaysWhatItLacks() async throws {
        var f = try fixture()
        f.host.folderExists = { _ in false }
        f.config.value.workspaces = [WorkspaceInfo(name: "Acme")]
        let checks = try await f.checks(.workspace)
        #expect(checks.count == 4)
        #expect(checks.allSatisfy { $0.status == .fail && $0.subject == "Acme" })
        // The folder has a space, so the command quotes it.
        #expect(checks.first?.fix == "mkdir -p '/dev root/Acme'")
        f.config.value.workspaces = []
        #expect(try await f.checks(.workspace).first?.text.contains("isn't configured") == true)
    }

    @Test func aMissingCloneNamesTheCloneCommand() async throws {
        var f = try fixture()
        f.config.value.workspaces[0].alwaysInclude = ["acme/widgets", "acme/api", "acme/*", "bare"]
        f.host.clones = { _ in [Self.clone("acme/widgets")] }
        let checks = try await f.checks(.clone)
        #expect(checks.map(\.subject) == ["Acme: acme/api", "Acme: bare", "Acme"])
        #expect(checks.map(\.status) == [.warn, .warn, .ok])
        #expect(checks.first?.fix == "gh repo clone acme/api '/dev root/Acme/api'")
        let gitlab = WorkspaceInfo(name: "Acme", provider: "gitlab", cli: "glab", host: "git.example.com")
        #expect(MachineDoctor.cloneCommand("acme/sub/api", workspace: gitlab, folder: "/d/Acme")
            == "GITLAB_HOST=git.example.com glab repo clone acme/sub/api /d/Acme/api")
    }

    /// `ok` means an issue opens here, by `start-work`'s own rule: a folder
    /// with the repo's name isn't enough when its `origin` is another repo.
    @Test func aCloneAnIssueWouldNotOpenInIsTold() async throws {
        var f = try fixture()
        // A fork in the folder: `git clone` can't go there either.
        f.host.clones = { _ in [Self.clone("me/widgets", folder: "widgets")] }
        let fork = try #require(try await f.checks(.clone).first { $0.subject == "Acme: acme/widgets" })
        #expect(fork.status == .warn)
        #expect(fork.text == "/dev root/Acme/widgets has another origin (me/widgets on github.com), so an issue sent for it is refused")
        #expect(fork.fix?.contains("move the folder away and then run gh repo clone acme/widgets") == true)
        #expect(!(try await f.checks(.clone)).contains { $0.status == .ok })

        // The clone its worktrees belong to sits outside the dev root.
        var outside = Self.clone("acme/widgets")
        outside.path = "/elsewhere/widgets"
        outside.found = .throughWorktrees(["/dev root/Acme/widgets-7-fix"])
        f.host.clones = { [outside] _ in [outside] }
        let far = try #require(try await f.checks(.clone).first)
        #expect(far.text.contains("an issue sent for it is refused"))
        #expect(far.fix?.contains("outside /dev root") == true)

        // Its worktrees point to a clone that is gone: cloning again would split them.
        f.host.clones = { _ in [Self.clone("acme/widgets", usable: false)] }
        let gone = try #require(try await f.checks(.clone).first)
        #expect(gone.status == .warn && gone.text.contains("work for it is refused"))
        #expect(gone.fix?.contains("don't clone the repo again") == true)
    }

    /// The policy counts an auto-review repo as tracked, so the doctor looks
    /// for its clone too, and for one named in both lists once.
    @Test func anAutoReviewRepoNeedsACloneToo() async throws {
        let f = try fixture()
        f.config.value.workspaces[0].autoReviewRepos = ["acme/api", "Acme/Widgets"]
        let checks = try await f.checks(.clone)
        #expect(checks.map(\.subject) == ["Acme: acme/api", "Acme"])
        #expect(checks.first?.fix == "gh repo clone acme/api '/dev root/Acme/api'")
    }

    @Test func aGitLabCloneIsMatchedByItsHost() async throws {
        var f = try fixture()
        f.config.value.workspaces[0].provider = "gitlab"
        f.config.value.workspaces[0].host = "git.example.com"
        f.host.clones = { _ in [StartWorkClone(
            name: "widgets", path: "/dev root/Acme/widgets", remote: .init(host: "git.example.com", slug: "acme/widgets"))] }
        #expect(try await f.checks(.clone).map(\.status) == [.ok])
        // The same repo name on github.com is another repo.
        f.host.clones = { _ in [Self.clone("acme/widgets")] }
        #expect(try await f.checks(.clone).first?.text.contains("has another origin") == true)
    }

    // MARK: Jira

    func jiraFixture() throws -> Fixture {
        var f = try fixture()
        f.config.value.workspaces[0].alwaysInclude = []
        f.config.value.workspaces[0].taskProvider = "jira"
        f.config.value.workspaces[0].jiraSite = "https://acme.atlassian.net/"
        f.config.value.workspaces[0].jiraProjectKey = "ACME"
        f.host.clones = { _ in [Self.clone("acme/app")] }
        return f
    }

    /// Its tickets go by project key, so listing no repo isn't a failure.
    /// What is refused is named, and its clone isn't called useless.
    @Test func aJiraWorkspaceThatListsNoRepoStillTakesItsTickets() async throws {
        let f = try jiraFixture()
        let checks = try await f.checks()
        #expect(!checks.contains { $0.status == .fail }, "\(checks)")
        #expect(!checks.contains { $0.area == .clone }, "\(checks)")
        let row = try #require(checks.first { $0.area == .workspace })
        #expect(row.text == "it lists no repo, so it takes only Jira tickets: pull requests and tasks without a ticket are refused")
        #expect(row.fix == "crow workspace edit --workspace Acme --always-include acme/app")
        // The policy and `start-work` agree that the ticket is taken.
        let url = "https://acme.atlassian.net/browse/ACME-3"
        #expect(MachineDispatchPolicy.trackedURL(url, kind: .issue, workspace: "Acme", config: f.config.value) == .success(url))
        // With only explore runs, nothing it is sent is refused.
        try f.identity.setDispatch(MachineDispatchSettings(enabled: true, workspaces: ["Acme"], kinds: [.explore]))
        #expect(try await f.checks(.workspace).map(\.status) == [.ok])
        // With only reviews, its tickets don't count: no pull request is taken.
        try f.identity.setDispatch(MachineDispatchSettings(enabled: true, workspaces: ["Acme"], kinds: [.review]))
        #expect(try await f.checks(.workspace).map(\.status) == [.fail])
    }

    @Test func aJiraWorkspaceSaysWhyItsTicketsAreRefused() async throws {
        var f = try jiraFixture()
        // Two clones, and nothing says which one a ticket is for.
        f.host.clones = { _ in [Self.clone("acme/app"), Self.clone("acme/web")] }
        let ambiguous = try #require(try await f.checks(.clone).first)
        #expect(ambiguous.text.contains("its Jira tickets are refused") && ambiguous.text.contains("ambiguous"))
        f.config.value.workspaces[0].jiraProjectKey = nil
        let noKey = try await f.checks(.workspace)
        #expect(noKey.map(\.status) == [.fail, .warn])
        #expect(noKey.last?.fix == "crow workspace edit --workspace Acme --jira-site <site> --jira-project-key <KEY>")
    }

    @Test func aMachineThatTakesOnlyManagersNeedsNoRepo() async throws {
        var f = try fixture()
        try f.identity.setDispatch(MachineDispatchSettings(enabled: true, workspaces: ["Acme"], kinds: [.manager]))
        f.config.value.workspaces[0].alwaysInclude = ["bare"]
        f.host.clones = { _ in [] }
        #expect(try await f.checks().filter { $0.area == .clone || $0.area == .workspace }.map(\.status) == [.ok])
    }

    @Test func anUntrackedCloneKeepsTheListItAddsTo() async throws {
        var f = try fixture()
        f.host.clones = { _ in [Self.clone("acme/widgets"), Self.clone("acme/extra")] }
        let check = try #require(try await f.checks(.clone).first { $0.status == .warn })
        #expect(check.text.contains("acme/extra"))
        // `--always-include` replaces the list, so the one in place is restated.
        #expect(check.fix == "crow workspace edit --workspace Acme --always-include acme/widgets --always-include acme/extra")
    }

    @Test func aRepoThatOpensInAnotherWorkspaceIsTold() async throws {
        let f = try fixture()
        f.config.value.workspaces.insert(WorkspaceInfo(name: "First", alwaysInclude: ["acme/widgets"]), at: 0)
        let check = try #require(try await f.checks(.clone).first)
        #expect(check.status == .warn)
        #expect(check.text.contains("opens in workspace First"))
    }

    @Test func aMachineThatTakesOnlyReviewsNeedsNoClone() async throws {
        var f = try fixture()
        try f.identity.setDispatch(MachineDispatchSettings(enabled: true, workspaces: ["Acme"], kinds: [.review]))
        f.host.clones = { _ in [] }
        #expect(try await f.checks(.clone).isEmpty)
    }

    /// The doctor and the policy agree: what it calls cloned is what a
    /// dispatched run finds.
    @Test func aCloneCountsAsTheDispatchPolicyCountsIt() {
        let renamed = StartWorkClone(name: "w", path: "/d/w", remote: .init(host: "github.com", slug: "acme/widgets"))
        let sameFolder = StartWorkClone(name: "Widgets", path: "/d/Widgets", remote: nil)
        #expect(DispatchPlacement.holds([renamed], repo: "Acme/Widgets"))
        #expect(DispatchPlacement.holds([sameFolder], repo: "acme/widgets"))
        #expect(!DispatchPlacement.holds([renamed], repo: "acme/other"))
        #expect(!DispatchPlacement.holds([Self.clone("acme/widgets", usable: false)], repo: "acme/widgets"))
    }

    // MARK: Tailscale

    @Test(arguments: [
        ("{}", "tailscale serve --bg 8787"),
        // Plain HTTP on 80 leaves 443 free.
        (#"{"TCP":{"80":{"HTTP":true}},"Web":{"mini.tail.example:80":{"Handlers":{"/":{"Proxy":"http://127.0.0.1:8787"}}}}}"#,
         "tailscale serve --bg 8787"),
        // 443 is in use, by another service or for one path: it is left
        // alone, since `serve` would replace it.
        (MachineDoctorTests.served.replacingOccurrences(of: "8787", with: "3000"), "tailscale serve --https=8443 --bg 8787"),
        (MachineDoctorTests.served.replacingOccurrences(of: #""/""#, with: #""/mcp""#), "tailscale serve --https=8443 --bg 8787"),
        (#"{"TCP":{"443":{"TCPForward":"127.0.0.1:22"},"8443":{"HTTPS":true}}}"#, "tailscale serve --https=8444 --bg 8787"),
        (#"{"Foreground":{"a":\#(MachineDoctorTests.served.replacingOccurrences(of: "8787", with: "3000"))}}"#,
         "tailscale serve --https=8443 --bg 8787"),
        // A proxy that only misses this Crow (it speaks plain HTTP, at the
        // root) opens nothing, so the address may be taken.
        (MachineDoctorTests.served.replacingOccurrences(of: "http://", with: "https+insecure://"), "tailscale serve --bg 8787"),
        (MachineDoctorTests.served.replacingOccurrences(of: ":8787", with: ":8787/foo"), "tailscale serve --bg 8787"),
        ("no serve config", "Run tailscale serve status to see why"),
    ])
    func anAddressThatDoesntOpenThisCrowIsTold(serve: String, fix: String) async throws {
        var f = try fixture()
        f.host.tailscale = Self.tailscale(serve)
        let checks = try await f.checks(.tailscale)
        #expect(checks.map(\.status) == [.warn])
        #expect(checks.first?.fix == fix)
    }

    /// Tailscale keeps an entry under the name a machine had, and neither
    /// address opens then.
    @Test func anAddressUnderTheMachinesOldNameIsTold() async throws {
        var f = try fixture()
        f.host.tailscale = Self.tailscale(Self.served.replacingOccurrences(of: "mini.", with: "oldname."))
        let check = try #require(try await f.checks(.tailscale).first)
        #expect(check.status == .warn)
        #expect(check.text.contains("It still serves it as oldname.tail.example, and this machine is now mini.tail.example"))
        #expect(check.fix == "tailscale serve --bg 8787")
    }

    /// The doctor is fine with an address exactly when `crow machines peers`
    /// has one.
    @Test func theDoctorAndThePeerListAgreeOnWhatReachesThisCrow() async throws {
        var f = try fixture()
        func at(_ site: String, _ proxy: String, https: Bool = true) -> String {
            let port = site.split(separator: ":").last!
            return #"{"TCP":{"\#(port)":{"\#(https ? "HTTPS" : "HTTP")":true}},"Web":{"\#(site)":{"Handlers":{"/":{"Proxy":"\#(proxy)"}}}}}"#
        }
        for serve in [
            Self.served, #"{"Foreground":{"abc":\#(Self.served)}}"#, "{}",
            at("mini.tail.example:8443", "http://localhost:8787/"), at("mini.tail.example:443", "http://127.0.0.1:3000"),
            at("mini.tail.example:443", "https+insecure://127.0.0.1:8787"), at("mini.tail.example:443", "http://127.0.0.1:8787/foo"),
            at("mini.tail.example:443", "http://192.0.2.4:8787"), at("oldname.tail.example:443", "http://127.0.0.1:8787"),
            at("mini.tail.example:80", "http://127.0.0.1:8787", https: false),
        ] {
            f.host.tailscale = Self.tailscale(serve)
            let url = TailscaleStatus.serveURL(Data(serve.utf8), dnsName: "mini.tail.example", port: 8787)
            let check = try #require(try await f.checks(.tailscale).first)
            #expect((check.status == .ok) == (url != nil), "\(serve)")
            if let url { #expect(check.text == "\(url) reaches this Crow on your tailnet") }
        }
    }

    @Test func anotherPortIsToldOnlyWhereOtherCrowsLookForThisOne() async throws {
        var f = try fixture()
        f.host.tailscale = Self.tailscale(Self.served.replacingOccurrences(of: "443", with: "8443"))
        #expect(try await f.checks(.tailscale).map(\.status) == [.ok])
        try ExperimentFlags.startTrial(.machinesTailnet, now: Self.t0, in: &f.config.value)
        let check = try #require(try await f.checks(.tailscale).first)
        #expect(check.status == .warn && check.text.contains("look for it on port 443"))
    }

    @Test func aFunnelAndAMissingWebPasswordAreTold() async throws {
        var f = try fixture()
        f.config.value.webAuth = nil
        f.host.tailscale = Self.tailscale(
            Self.served.replacingOccurrences(of: "443", with: "8443").dropLast() + #","AllowFunnel":{"mini.tail.example:8443":true}}"#)
        let checks = try await f.checks(.tailscale)
        #expect(checks.map(\.status) == [.warn, .warn])
        #expect(checks.first?.text.contains("https://mini.tail.example:8443 is open to the internet") == true)
        #expect(checks.first?.fix?.hasPrefix("tailscale serve --https=8443 --bg 8787") == true)
        #expect(checks.last?.fix == "crow web-password set")
    }

    @Test func aTailscaleThatIsMissingSilentOrStoppedIsTold() async throws {
        var f = try fixture()
        f.host.tailscale = Self.tailscale(failing: .notInstalled)
        #expect(try await f.checks(.tailscale).first?.text.contains("isn't installed") == true)
        f.host.tailscale = Self.tailscale(failing: .failed("tailscale status didn't answer in time"))
        #expect(try await f.checks(.tailscale).first?.text.contains("didn't answer in time") == true)
        f.host.tailscale = Self.tailscale(Self.served, state: "Stopped")
        #expect(try await f.checks(.tailscale).first?.fix == "tailscale up")
        f.host.tailscale = Self.tailscale(Self.served, dnsName: "")
        #expect(try await f.checks(.tailscale).first?.text.contains("no DNS name") == true)
    }
}
