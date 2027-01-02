import CrowCore
import CrowIPC
import CrowPersistence
import Foundation
import Testing
@testable import CrowDaemon

#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

/// ADR 0057: dispatch sends the workspace's machine key, and everything else
/// sends the gateway key. Same fakes as the dispatch poller's and the machine
/// picker's tests. Every key is a fake.
@Suite("Machine key for dispatch (ADR 0057)")
struct MachineKeyDispatchTests {
    typealias Poller = MachineDispatchServiceTests
    typealias Picker = MachinePickerDaemonTests

    static let machineKey = "crv_machine_" + String(repeating: "0f", count: 24)
    static let otherKey = "crv_machine_" + String(repeating: "1e", count: 24)
    static let reference = "op://Vault/Machine/key"

    /// What Corveil lets a machine key call. Anything else answers 401.
    static func allowed(_ request: URLRequest) -> Bool {
        let path = request.url?.path ?? ""
        let parts = path.split(separator: "/").map(String.init)
        switch request.httpMethod ?? "GET" {
        case "GET":
            return ["/api/worker-runs", "/api/crow/machines", "/api/auth/whoami"].contains(path)
                || (parts.count == 3 && parts[1] == "worker-runs")
        case "POST":
            return path == "/api/crow/dispatch"
                || (parts.count == 4 && parts[1] == "worker-runs" && ["claim", "heartbeat", "complete"].contains(parts[3]))
        default: return false
        }
    }

    static func auth(_ request: URLRequest) -> String {
        (request.value(forHTTPHeaderField: "Authorization") ?? "").replacingOccurrences(of: "Bearer ", with: "")
    }

    /// Sets the key, and confirms `org` as the gateway's: `org-1` is the one
    /// the fake Corveil names for a key it has no other org for.
    static func setKey(_ key: String?, org: String? = "org-1", on names: [String], in config: inout AppConfig) {
        for i in config.workspaces.indices where names.contains(config.workspaces[i].name) {
            config.workspaces[i].gateway?.machineKey = key
            config.workspaces[i].gateway?.machineKeyOrg = key == nil ? nil : org
        }
    }

    /// The poller's fixture with a machine key on both workspaces.
    func poller(_ key: String? = machineKey, on names: [String] = ["Acme", "Other"]) throws -> Poller.Fixture {
        let f = try Poller().fixture()
        Self.setKey(key, on: names, in: &f.config.value)
        return f
    }

    /// Nothing that leaves the poller for a person names a key.
    func leaksNothing(_ f: Poller.Fixture) async -> Bool {
        let text = f.logs.value.joined(separator: "\n") + "\(await f.service.status())"
        return ![Self.machineKey, Self.otherKey, Poller.key, Poller.keyB].contains { text.contains($0) }
    }

    func destination(_ f: Poller.Fixture) async -> [String: JSONValue] {
        await f.service.status()["destinations"]?.arrayValue?.first?.objectValue ?? [:]
    }

    // MARK: - The poller

    @Test func aRunIsListedClaimedAndCompletedWithTheMachineKeyAlone() async throws {
        let f = try poller()
        let id = Poller().queue(f, Poller.run(mode: "manager", ticketURL: nil, prompt: "Triage"))
        f.recorder.results.value["create-manager"] = ["session_id": .string(UUID().uuidString), "name": .string("M")]
        await Poller().pass(f)
        #expect(f.corveil.claims() == ["/api/worker-runs/\(id)/claim"])
        #expect(f.corveil.completions[id] != nil)
        #expect(f.corveil.requests.count >= 4)
        for request in f.corveil.requests {
            // The machine key, or the run token its claim returned.
            #expect([Self.machineKey, "crv_run_TEST"].contains(Self.auth(request)), "\(request.url?.path ?? "")")
            #expect(Self.allowed(request), "\(request.httpMethod ?? "") \(request.url?.path ?? "")")
        }
        #expect(await destination(f)["credential"] == .string("machine_key"))
        #expect(await leaksNothing(f))
    }

    @Test func withoutAMachineKeyEveryCallCarriesTheGatewayKeyAsBefore() async throws {
        let f = try poller(nil)
        let id = Poller().queue(f, Poller.run(mode: "manager", ticketURL: nil, prompt: "Triage"))
        f.recorder.results.value["create-manager"] = ["session_id": .string(UUID().uuidString), "name": .string("M")]
        await Poller().pass(f)
        #expect(f.corveil.completions[id] != nil)
        #expect(f.corveil.requests.allSatisfy { [Poller.key, "crv_run_TEST"].contains(Self.auth($0)) })
        #expect(await destination(f)["credential"] == .string("gateway_key"))
        // The same destinations, ids included, as before machine keys.
        let (now, _) = DispatchDestination.all(in: f.config.value) { _ in nil }
        let (before, _) = MachineHeartbeatService.destinations(in: f.config.value) { _ in nil }
        #expect(now.map(\.id) == before.map(\.id) && now.map(\.key) == before.map(\.apiKey))
    }

    @Test func aRefusedMachineKeySaysSoAndNeverFallsBackToTheGatewayKey() async throws {
        let f = try poller()
        f.corveil.rejectedKeys = [Self.machineKey]
        Poller().queue(f, Poller.run())
        for _ in 0..<5 {
            await Poller().pass(f)
            f.advance(3600)
        }
        #expect(!f.corveil.requests.isEmpty)
        #expect(f.corveil.requests.allSatisfy { Self.auth($0) == Self.machineKey })
        #expect(f.recorder.calls.value.isEmpty)
        let error = try #require(await destination(f)["last_error"]?.stringValue)
        #expect(error.contains("refused the machine key of workspace Acme"))
        #expect(error.contains("401"))
        #expect(error.contains("crow gateway machine-key set"))
        #expect(f.logs.value.contains { $0.contains("refused the machine key") })
        #expect(await leaksNothing(f))
    }

    /// A Corveil from before machine keys takes the key for nobody's.
    @Test func aClaimRefusedForTheKeySaysWhatToDo() async throws {
        let f = try poller()
        let id = Poller().queue(f, Poller.run())
        f.corveil.claimAnswer[id] = (401, #"{"error":{"type":"authentication_error","message":"invalid key"}}"#)
        await Poller().pass(f)
        #expect(f.recorder.calls.value.isEmpty)
        #expect(f.logs.value.contains { $0.contains("run \(id)") && $0.contains("refused the machine key") })
    }

    @Test(arguments: ["", "sk-citadel-TESTTESTTEST-A", "crv_machine_short"])
    func aStoredValueThatIsntAMachineKeyIsNeverSent(_ bad: String) async throws {
        let f = try poller(bad)
        Poller().queue(f, Poller.run())
        await Poller().pass(f)
        #expect(f.corveil.requests.isEmpty)
        let error = try #require(await destination(f)["last_error"]?.stringValue)
        #expect(error.contains("isn't a whole machine key"))
        #expect(error.contains("Nothing is sent with the gateway key instead"))
        #expect(bad.isEmpty || !error.contains(bad))
    }

    @Test func aReferencedMachineKeyIsReadAndAnUnreadableOneSendsNothing() async throws {
        let f = try poller(Self.reference)
        Poller().queue(f, Poller.run(mode: "manager", ticketURL: nil, prompt: "Triage"))
        await Poller().pass(f)
        f.advance(3600)
        await Poller().pass(f)
        #expect(f.corveil.requests.isEmpty)

        f.secrets.value[Self.reference] = Self.machineKey
        #expect(await Poller().eventually {
            f.advance(3600)
            await Poller().pass(f)
            return !f.corveil.requests.isEmpty
        })
        #expect(f.corveil.requests.allSatisfy { [Self.machineKey, "crv_run_TEST"].contains(Self.auth($0)) })
        #expect(await leaksNothing(f))
    }

    /// Someone put the gateway key in the 1Password item: refused, and fixing
    /// the item is enough.
    @Test func aReferenceThatHoldsAnotherKindOfKeyIsNotSentAndIsReadAgain() async throws {
        let f = try poller(Self.reference)
        f.secrets.value[Self.reference] = "sk-citadel-TESTTESTTEST-A"
        #expect(await Poller().eventually {
            await Poller().pass(f)
            return await destination(f)["last_error"]?.stringValue?.contains("isn't a machine key") == true
        })
        #expect(f.corveil.requests.isEmpty)
        f.secrets.value[Self.reference] = Self.machineKey
        #expect(await Poller().eventually {
            f.advance(3600)
            await Poller().pass(f)
            return f.corveil.requests.contains { Self.auth($0) == Self.machineKey }
        })
        #expect(await leaksNothing(f))
    }

    /// Each workspace's own key: one with a machine key never borrows from, or
    /// lends to, one without, though both are on one gateway key.
    @Test func aWorkspaceWithoutOneKeepsItsGatewayKeyOnly() async throws {
        let f = try poller(on: ["Acme"])
        let (list, unresolved) = DispatchDestination.all(in: f.config.value) { _ in nil }
        #expect(!unresolved)
        #expect(Dictionary(uniqueKeysWithValues: list.map { ($0.workspaces, $0.key) })
            == [["Acme"]: Self.machineKey, ["Other"]: Poller.key])
    }

    /// Corveil lists Acme's run under Other's gateway key too (same org), but
    /// that key never claims it, whatever is wrong with Acme's machine key.
    @Test(arguments: ["refused", "unusable", "unread"])
    func anotherWorkspacesGatewayKeyNeverStandsInForAMachineKey(_ problem: String) async throws {
        let f = try poller(["refused": Self.machineKey, "unusable": "crv_machine_short", "unread": Self.reference][problem],
                           on: ["Acme"])
        if problem == "refused" { f.corveil.rejectedKeys = [Self.machineKey] }
        Poller().queue(f, Poller.run())
        for _ in 0..<4 {
            await Poller().pass(f)
            f.advance(600)
        }
        // Other's key does poll, and read the run.
        #expect(f.corveil.requests.contains { $0.url?.path == "/api/worker-runs" && Self.auth($0) == Poller.key })
        #expect(f.corveil.claims().isEmpty)
        #expect(f.corveil.completions.isEmpty)
        #expect(f.recorder.calls.value.isEmpty)
    }

    // MARK: - The org

    /// Connect manages the gateway, so the org it belongs to is known.
    static func connect(_ config: inout AppConfig, org: String, base: String, secret: String) {
        config.corveilConnection = CorveilConnection(
            baseURL: base, clientID: "client", orgKeys: [CorveilOrgKey(orgID: org, orgName: "Acme Org")], orgKeySecrets: [org: secret])
        for i in config.workspaces.indices where config.workspaces[i].gateway?.baseURL == base {
            config.workspaces[i].gateway?.customHeaders = ["x-citadel-api-key": secret]
        }
    }

    @Test(arguments: [true, false])
    func aMachineKeyOfAnotherOrgTakesNoWork(sameOrg: Bool) async throws {
        let f = try poller()
        Self.connect(&f.config.value, org: "org-acme", base: Poller.base, secret: Poller.key)
        f.corveil.orgByKey[Self.machineKey] = sameOrg ? "ORG-ACME" : "org-elsewhere"
        let id = Poller().queue(f, Poller.run())
        await Poller().pass(f)
        if sameOrg {
            #expect(f.corveil.claims() == ["/api/worker-runs/\(id)/claim"])
        } else {
            #expect(f.corveil.paths("GET") == ["/api/auth/whoami"])
            #expect(f.corveil.claims().isEmpty)
            #expect(await destination(f)["last_error"]?.stringValue?.contains("belongs to another Corveil org") == true)
        }
    }

    /// A gateway entered by hand, whose org nobody has confirmed. The key may
    /// well be another org's, so nothing is taken until the operator says.
    @Test(arguments: ["org-elsewhere", "3f2b8c1e-0000-4000-8000-00000000000a", "$(rm -rf ~)"])
    func aGatewayWhoseOrgIsUnknownTakesNoWorkUntilItIsConfirmed(_ org: String) async throws {
        let f = try poller()
        Self.setKey(Self.machineKey, org: nil, on: ["Acme", "Other"], in: &f.config.value)
        f.corveil.orgByKey[Self.machineKey] = org
        let id = Poller().queue(f, Poller.run(mode: "manager", ticketURL: nil, prompt: "Triage"))
        f.recorder.results.value["create-manager"] = ["session_id": .string(UUID().uuidString), "name": .string("M")]
        for _ in 0..<4 {
            await Poller().pass(f)
            f.advance(3600)
        }
        #expect(Set(f.corveil.paths("GET")) == ["/api/auth/whoami"])
        #expect(f.corveil.claims().isEmpty && f.recorder.calls.value.isEmpty)
        let error = try #require(await destination(f)["last_error"]?.stringValue)
        #expect(error.contains("doesn't know which Corveil org") && error.contains(org))
        // Only an id that can be nothing else goes into a command to paste.
        let safe = CorveilMachineKey.orgID(org) ?? "ORG_ID"
        #expect(error.contains("confirm-org --workspace \"Acme\" --workspace \"Other\" --org \(safe)`"))

        // Confirmed as another org than the key's: refused. As the key's: taken.
        Self.setKey(Self.machineKey, org: "org-acme", on: ["Acme", "Other"], in: &f.config.value)
        f.advance(60)
        await Poller().pass(f)
        #expect(f.corveil.claims().isEmpty)
        #expect(await destination(f)["last_error"]?.stringValue?.contains("another Corveil org") == true)
        Self.setKey(Self.machineKey, org: org, on: ["Acme", "Other"], in: &f.config.value)
        f.advance(60)
        await Poller().pass(f)
        #expect(f.corveil.claims() == ["/api/worker-runs/\(id)/claim"])
    }

    /// One workspace's confirmed org says nothing about another gateway's.
    @Test func aConfirmedOrgCountsForItsOwnWorkspaceOnly() throws {
        let f = try poller()
        Self.setKey(Self.machineKey, org: nil, on: ["Other"], in: &f.config.value)
        let (list, _) = DispatchDestination.all(in: f.config.value) { _ in nil }
        let whoami = Data(#"{"user_id":"u","org_id":"org-1"}"#.utf8)
        #expect(list.count == 2)
        #expect(list.filter { $0.orgProblem(whoami: whoami) == nil }.map(\.workspaces) == [["Acme"]])
        // An answer that names no org proves nothing.
        #expect(list.allSatisfy { $0.orgProblem(whoami: Data("{}".utf8)) != nil })
    }

    /// The gateway's org becomes known, or changes, after the key was checked.
    @Test func theOrgIsCheckedAgainOnceTheConnectionNamesAnother() async throws {
        let f = try poller()
        await Poller().pass(f)
        #expect(await destination(f)["last_error"]?.stringValue == nil)
        Self.connect(&f.config.value, org: "org-acme", base: Poller.base, secret: Poller.key)
        Poller().queue(f, Poller.run())
        f.advance(60)
        await Poller().pass(f)
        #expect(f.corveil.claims().isEmpty)
        #expect(await destination(f)["last_error"]?.stringValue?.contains("another Corveil org") == true)
    }

    // MARK: - Sending and picking

    func picker(_ key: String? = machineKey) throws -> Picker.Fixture {
        let f = try Picker().fixture(cpu: 0.5)
        Self.setKey(key, on: ["Acme"], in: &f.config.value)
        return f
    }

    @Test func createManagerAndDispatchSendUseTheMachineKey() async throws {
        let f = try picker()
        let machines = Picker.machines([Picker.row()])
        f.transport.script([
            .status(200, machines), .status(200, #"{"user_id":"u","org_id":"org-1"}"#), .status(201, Picker.queued)])
        _ = try await f.createManager(["workspace": .string("Acme"), "host": .string("auto"), "prompt": .string("Hi")])
        f.transport.script([.status(200, machines), .status(201, Picker.queued)])
        _ = try await f.handlers["dispatch-send"]!([
            "workspace": .string("Acme"), "url": .string("https://github.com/acme/widgets/issues/3"),
        ])
        #expect(f.paths() == ["/api/crow/machines", "/api/auth/whoami", "/api/crow/dispatch",
                              "/api/crow/machines", "/api/crow/dispatch"])
        #expect(f.transport.requests.allSatisfy { Self.auth($0) == Self.machineKey && Self.allowed($0) })
    }

    @Test(arguments: [machineKey, "crv_machine_short", reference])
    func aSendWithAKeyThatCantBeUsedFailsClearlyAndSendsNoGatewayKey(_ key: String) async throws {
        let f = try picker(key)
        f.setPicker(on: false)
        f.transport.script([.status(401, #"{"error":{"type":"authentication_error","message":"invalid key"}}"#)])
        do {
            _ = try await f.handlers["dispatch-send"]!([
                "workspace": .string("Acme"), "url": .string("https://github.com/acme/widgets/issues/3"),
            ])
            Issue.record("it was sent")
        } catch {
            #expect(error.localizedDescription.contains("machine key"), "\(error.localizedDescription)")
            #expect(!error.localizedDescription.contains(key))
        }
        #expect(f.transport.requests.allSatisfy { Self.auth($0) == Self.machineKey })
        #expect(f.transport.requests.count == (key == Self.machineKey ? 1 : 0))
    }

    /// Acme has a machine key, the two other workspaces don't yet: both keys
    /// list the same machines, and each shows once.
    @Test func machinesListedUnderBothKeysShowOnce() async throws {
        let f = try picker()
        f.setPicker(on: false)
        f.transport.script([.status(200, Picker.machines([Picker.row()]))])
        let out = try await f.handlers["machines-list"]!([:])
        #expect(Set(f.transport.requests.map(Self.auth)) == [Self.machineKey, Picker.keyA])
        #expect(out["machines"]?.arrayValue?.count == 1)
    }

    /// Corveil doesn't let a machine key read live sessions, so it isn't sent
    /// there, and a gateway key that lists the same machine still answers.
    @Test(arguments: [true, false])
    func sessionsAreNeverReadWithAMachineKey(onEveryWorkspace: Bool) async throws {
        let f = try Picker().sessionsFixture(pickerOn: false)
        Self.setKey(Self.machineKey, on: ["Acme"], in: &f.config.value)
        if !onEveryWorkspace {
            f.config.value.workspaces.append(WorkspaceInfo(name: "Beta", uploadSessionLogs: true, gateway: WorkspaceGateway(
                baseURL: try #require(f.config.value.workspaces[0].gateway?.baseURL),
                customHeaders: ["x-citadel-api-key": Picker.keyB])))
        }
        let out = try await f.handlers["machines-list"]!(["sessions": .bool(true)])
        let sent = f.transport.requests.filter { Self.auth($0) == Self.machineKey }
        #expect(!sent.isEmpty && sent.allSatisfy(Self.allowed))
        #expect(out["sessions_errors"]?.arrayValue?.contains { "\($0)".contains("uses a machine key") } == true)
        let mini = try #require(Picker.rows(out)["Mini"])
        if onEveryWorkspace {
            #expect(mini["sessions"] == .null)
        } else {
            #expect(mini["sessions"]?.arrayValue?.isEmpty == false)
        }
    }

    @Test func aPromptIsNeverSentWhileTheGatewaysOrgIsUnknown() async throws {
        let f = try picker()
        Self.setKey(Self.machineKey, org: nil, on: ["Acme"], in: &f.config.value)
        let whoami = Picker.Transport.Answer.status(200, #"{"user_id":"u","org_id":"org-elsewhere","org_name":"Elsewhere\nInc"}"#)
        f.transport.script([whoami])
        do {
            _ = try await f.handlers["dispatch-send"]!([
                "workspace": .string("Acme"), "url": .string("https://github.com/acme/widgets/issues/3"),
            ])
            Issue.record("it was sent")
        } catch {
            #expect(error.localizedDescription.contains("org ElsewhereInc (org-elsewhere)"), "\(error.localizedDescription)")
        }
        #expect(f.paths() == ["/api/auth/whoami"])
        f.transport.script([.status(200, Picker.machines([Picker.row()])), whoami])
        await #expect(throws: (any Error).self) {
            _ = try await f.createManager(["workspace": .string("Acme"), "host": .string("auto"), "prompt": .string("Hi")])
        }
        #expect(!f.paths().contains("/api/crow/dispatch"))
    }

    @Test func aPromptIsNeverSentToAnotherOrg() async throws {
        let f = try picker()
        f.setPicker(on: false)
        Self.connect(&f.config.value, org: "org-acme", base: "https://corveil.example", secret: Picker.keyB)
        f.transport.script([.status(200, #"{"user_id":"u","org_id":"org-elsewhere"}"#)])
        await #expect(throws: (any Error).self) {
            _ = try await f.handlers["dispatch-send"]!([
                "workspace": .string("Acme"), "url": .string("https://github.com/acme/widgets/issues/3"),
            ])
        }
        #expect(f.paths() == ["/api/auth/whoami"])

        // The right org: asked once, then sent.
        f.transport.script([.status(200, #"{"user_id":"u","org_id":"org-acme"}"#), .status(201, Picker.queued)])
        for n in 3...4 {
            _ = try await f.handlers["dispatch-send"]!([
                "workspace": .string("Acme"), "url": .string("https://github.com/acme/widgets/issues/\(n)"),
            ])
        }
        #expect(f.paths() == ["/api/auth/whoami", "/api/auth/whoami", "/api/crow/dispatch", "/api/crow/dispatch"])
    }

    // MARK: - Everything else keeps the gateway key

    /// Registration, heartbeat, live-session push and log upload all take their
    /// key from these two, which a machine key must not change.
    @Test(arguments: [machineKey, reference, ""])
    func heartbeatFleetPushAndLogUploadKeepTheGatewayKey(_ key: String) async throws {
        var with = AppConfig()
        with.workspaces = MachineHeartbeatServiceTests.workspaces()
        let without = with
        Self.setKey(key, on: with.workspaces.map(\.name), in: &with)
        let a = MachineHeartbeatService.destinations(in: with) { _ in Self.machineKey }
        let b = MachineHeartbeatService.destinations(in: without) { _ in nil }
        #expect(a.0 == b.0 && a.1 == b.1 && !a.0.isEmpty)
        #expect(MachineHeartbeatService.signature(with) == MachineHeartbeatService.signature(without))
        #expect(DispatchDestination.signature(with) != DispatchDestination.signature(without))
        for (x, y) in zip(with.workspaces, without.workspaces) {
            let up = LogSyncCollector.resolvedUpload(for: x) { _ in Self.machineKey }
            #expect(up?.apiKey == LogSyncCollector.resolvedUpload(for: y) { _ in nil }?.apiKey)
            #expect(up?.apiKey.hasPrefix("crv_machine") == false)
        }
    }

    @Test func aHeartbeatThatGoesOutCarriesTheGatewayKey() async throws {
        let f = try Picker().fixture()
        Self.setKey(Self.machineKey, on: f.config.value.workspaces.map(\.name), in: &f.config.value)
        try ExperimentFlags.startTrial(.machinesIdentity, now: Date(), in: &f.config.value)
        let service = Picker().heartbeat(
            identity: f.identity, config: f.config, clock: f.clock, transport: f.transport, sampled: .init(0))
        await service.tick()
        #expect(!f.transport.requests.isEmpty)
        #expect(f.transport.requests.allSatisfy { [Picker.keyA, Picker.keyB].contains(Self.auth($0)) })
    }

    @Test func storedKeysAreRedactedByValueAndReferencesAreLeftOut() {
        var config = AppConfig()
        config.workspaces = MachineHeartbeatServiceTests.workspaces()
        Self.setKey("odd-hand-edited-value", on: ["Acme"], in: &config)
        Self.setKey(Self.reference, on: ["Corveil"], in: &config)
        Self.setKey("", on: ["RadiusMethod"], in: &config)
        #expect(DispatchDestination.storedMachineKeys(config) == ["odd-hand-edited-value"])
    }
}

/// The local doors that store a machine key: `gateway-machine-key-set`, and the
/// gateway writes that keep or drop it. Through the real router, on a temp
/// `config.json` (ADR 0012).
@Suite("Storing a machine key (ADR 0057)")
struct MachineKeySecretsTests {
    static let key = MachineKeyDispatchTests.machineKey
    static let base = "https://corveil.example"

    struct Fixture {
        let devRoot: String
        let router: CommandRouter
        func call(_ method: String, _ params: [String: JSONValue]) async -> JSONRPCResponse {
            await router.handle(request: JSONRPCRequest(id: 1, method: method, params: params))
        }
        func stored(_ name: String) -> WorkspaceGateway? {
            ConfigStore.loadConfig(devRoot: devRoot)?.workspaces.first { $0.name == name }?.gateway
        }
        func set(_ names: [String], _ key: String) async -> JSONRPCResponse {
            await call("gateway-machine-key-set", ["workspaces": .array(names.map { .string($0) }), "key": .string(key)])
        }
    }

    @MainActor func fixture() throws -> Fixture {
        let devRoot = FileManager.default.temporaryDirectory.appendingPathComponent("machine-key-rpc-\(UUID().uuidString)").path
        try FileManager.default.createDirectory(atPath: devRoot, withIntermediateDirectories: true)
        var config = AppConfig()
        let gateway = WorkspaceGateway(baseURL: Self.base, customHeaders: ["x-citadel-api-key": "sk-citadel-TESTTESTTEST"])
        config.workspaces = [
            WorkspaceInfo(name: "Acme", uploadSessionLogs: true, gateway: gateway),
            WorkspaceInfo(name: "Beta", uploadSessionLogs: true, gateway: gateway),
            WorkspaceInfo(name: "Quiet", uploadSessionLogs: false, gateway: gateway),
            WorkspaceInfo(name: "Bare"),
        ]
        try ConfigStore.saveConfig(config, devRoot: devRoot)
        return Fixture(devRoot: devRoot, router: makeCommandRouter(
            appState: AppState(), store: JSONStore.temporary(), git: .init(), devRoot: devRoot, cockpit: nil))
    }

    @Test @MainActor func setShowReplaceClearAndNoReadEverReturnsIt() async throws {
        let f = try fixture()
        defer { try? FileManager.default.removeItem(atPath: f.devRoot) }
        let set = await f.set(["Acme"], " \(Self.key)\n")
        #expect(set.error == nil)
        #expect(set.result?["machine_key"] == .string("set"))
        // Beta shares the Corveil and still sends the gateway key.
        #expect("\(set)".contains("Beta"))
        #expect(!"\(set)".contains("Quiet"))
        #expect(f.stored("Acme")?.machineKey == Self.key)
        #expect(f.stored("Acme")?.customHeaders["x-citadel-api-key"] == "sk-citadel-TESTTESTTEST")
        #expect(f.stored("Beta")?.machineKey == nil)

        for reveal in [false, true] {
            let got = await f.call("gateway-get", ["workspace": .string("Acme"), "reveal": .bool(reveal)])
            #expect(got.result?["machine_key"] == .string("set"))
            #expect(!"\(got)".contains("crv_machine"))
        }
        let all = await f.call("get-config", [:])
        #expect(!"\(all)".contains("crv_machine"))

        let ref = await f.set(["Acme", "Beta"], "op://Vault/Machine/key")
        #expect(ref.result?["machine_key"] == .string("op_reference"))
        #expect(f.stored("Beta")?.machineKey == "op://Vault/Machine/key")
        let shown = await f.call("gateway-get", ["workspace": .string("Acme"), "reveal": .bool(true)])
        #expect(!"\(shown)".contains("op://Vault/Machine"))

        let cleared = await f.call("gateway-machine-key-set", ["workspaces": .array([.string("Acme")]), "clear": .bool(true)])
        #expect(cleared.result?["machine_key"] == .string("none"))
        #expect(f.stored("Acme")?.machineKey == nil)
        #expect(f.stored("Acme")?.baseURL == Self.base)
    }

    @Test @MainActor func aBadRequestChangesNothingAndNeverQuotesTheValue() async throws {
        let f = try fixture()
        defer { try? FileManager.default.removeItem(atPath: f.devRoot) }
        for (names, key) in [
            (["Acme"], "sk-citadel-TESTFULLACCESS"), (["Acme"], "crv_machine_TESTTESTTESTTEST"), (["Acme"], ""),
            (["Acme", "Bare"], Self.key), (["Acme", "Nowhere"], Self.key), ([], Self.key),
        ] {
            let out = await f.set(names, key)
            #expect(out.error != nil, "\(names)")
            if !key.isEmpty { #expect(!"\(out)".contains(key)) }
            #expect(f.stored("Acme")?.machineKey == nil)
        }
        let both = await f.call("gateway-machine-key-set", [
            "workspaces": .array([.string("Acme")]), "key": .string(Self.key), "clear": .bool(true)])
        #expect(both.error != nil)
        let quiet = await f.set(["Quiet"], Self.key)
        #expect("\(quiet)".contains("upload is off"))
    }

    @Test @MainActor func aGatewayEditKeepsItOnTheSameCorveilOnly() async throws {
        let f = try fixture()
        defer { try? FileManager.default.removeItem(atPath: f.devRoot) }
        _ = await f.set(["Acme", "Beta"], Self.key)
        func edit(_ name: String, _ base: String, _ header: String) async -> JSONRPCResponse {
            await f.call("gateway-set", ["workspace": .string(name), "base_url": .string(base),
                                         "header_lines": .array([.string(header)])])
        }
        let same = await edit("Acme", Self.base + "/", "x-citadel-api-key:")
        #expect(same.result?["machine_key"] == .string("set"))
        #expect(same.result?["warnings"] == nil)
        #expect(f.stored("Acme")?.machineKey == Self.key)

        let rotated = await edit("Acme", Self.base, "x-citadel-api-key: sk-citadel-TESTROTATED")
        #expect(f.stored("Acme")?.machineKey == Self.key)
        #expect("\(rotated)".contains("another Corveil org"))

        let moved = await edit("Acme", "https://elsewhere.example", "x-citadel-api-key:")
        #expect(moved.result?["machine_key_removed"] == .bool(true))
        #expect(f.stored("Acme")?.machineKey == nil)

        let cleared = await f.call("gateway-set", ["workspace": .string("Beta"), "clear": .bool(true)])
        #expect(cleared.result?["machine_key_removed"] == .bool(true))
        #expect(f.stored("Beta") == nil)
    }

    static let org = "3f2b8c1e-0000-4000-8000-00000000000a"

    func confirm(_ f: Fixture, _ names: [String], _ org: String) async -> JSONRPCResponse {
        await f.call("gateway-machine-key-set", ["workspaces": .array(names.map { .string($0) }), "org": .string(org)])
    }

    @Test @MainActor func settingAKeyAsksForTheOrgAndConfirmingItStoresTheId() async throws {
        let f = try fixture()
        defer { try? FileManager.default.removeItem(atPath: f.devRoot) }
        // Nothing to confirm yet, and a name isn't an id.
        #expect(await confirm(f, ["Acme"], Self.org).error != nil)
        let set = await f.set(["Acme"], Self.key)
        #expect("\(set)".contains("which Corveil org the gateway of Acme") && "\(set)".contains("machine doctor"))
        #expect(await confirm(f, ["Acme"], "Acme Org").error != nil)
        #expect(await confirm(f, ["Acme", "Beta"], Self.org).error != nil)
        #expect(f.stored("Acme")?.machineKeyOrg == nil)

        let done = await confirm(f, ["Acme"], Self.org.uppercased())
        #expect(done.result?["machine_key_org"] == .string(Self.org) && done.result?["machine_key"] == .string("set"))
        #expect(f.stored("Acme")?.machineKey == Self.key && f.stored("Acme")?.machineKeyOrg == Self.org)
        let got = await f.call("gateway-get", ["workspace": .string("Acme")])
        #expect(got.result?["machine_key_org"] == .string(Self.org))

        // The org is the gateway's, so a new key is checked against it too.
        let replaced = await f.set(["Acme"], MachineKeyDispatchTests.otherKey)
        #expect(f.stored("Acme")?.machineKeyOrg == Self.org && !"\(replaced)".contains("which Corveil org"))
        _ = await f.call("gateway-machine-key-set", ["workspaces": .array([.string("Acme")]), "clear": .bool(true)])
        #expect(f.stored("Acme")?.machineKeyOrg == nil)
    }

    @Test @MainActor func anotherGatewayKeyNeedsTheOrgConfirmedAgain() async throws {
        let f = try fixture()
        defer { try? FileManager.default.removeItem(atPath: f.devRoot) }
        _ = await f.set(["Acme"], Self.key)
        _ = await confirm(f, ["Acme"], Self.org)
        func edit(_ header: String) async -> JSONRPCResponse {
            await f.call("gateway-set", ["workspace": .string("Acme"), "base_url": .string(Self.base),
                                         "header_lines": .array([.string(header)])])
        }
        _ = await edit("x-citadel-api-key:")
        #expect(f.stored("Acme")?.machineKeyOrg == Self.org)
        let changed = await edit("x-citadel-api-key: sk-citadel-TESTROTATED")
        #expect(f.stored("Acme")?.machineKey == Self.key && f.stored("Acme")?.machineKeyOrg == nil)
        #expect("\(changed)".contains("confirm-org"))
    }

    @Test func connectsOrgWinsOverAConfirmedOne() throws {
        var config = AppConfig()
        config.corveilConnection = CorveilConnection(
            baseURL: Self.base, clientID: "client", orgKeys: [CorveilOrgKey(orgID: "org-1")], orgKeySecrets: ["org-1": "sk-citadel-TESTNEW"])
        let gateway = WorkspaceGateway(baseURL: Self.base, customHeaders: ["x-citadel-api-key": "sk-citadel-TESTNEW"],
                                       machineKey: Self.key, machineKeyOrg: Self.org)
        config.workspaces = [WorkspaceInfo(name: "Acme", uploadSessionLogs: true, gateway: gateway)]
        #expect(DispatchDestination.expectedOrg(gateway, config) == "org-1")
        #expect(throws: (any Error).self) {
            _ = try SecretsRPC.applyMachineKey(.confirmOrg(Self.org), to: ["Acme"], in: &config)
        }
    }

    @Test func pickingAnOrgOnTheSameCorveilKeepsItAndOnAnotherDropsIt() throws {
        var config = AppConfig()
        config.corveilConnection = CorveilConnection(
            baseURL: Self.base, clientID: "client", orgKeys: [CorveilOrgKey(orgID: "org-1")], orgKeySecrets: ["org-1": "sk-citadel-TESTNEW"])
        func pick(_ base: String) throws -> WorkspaceGateway? {
            try SecretRoutes.resolveGatewayWrite(
                body: .init(baseURL: nil, headers: nil, clear: nil, orgId: "org-1"), config: config,
                stored: WorkspaceGateway(baseURL: base, customHeaders: ["a": "b"], machineKey: Self.key)).get()
        }
        #expect(try pick(Self.base)?.machineKey == Self.key)
        #expect(try pick("https://elsewhere.example")?.machineKey == nil)
    }

    @Test func aRemotePeerIsRefused() {
        #expect(RPCWebSocketHandler.localOnlyDenial(
            for: JSONRPCRequest(id: 1, method: "gateway-machine-key-set", params: [:]), devRoot: "/nonexistent") != nil)
    }
}
