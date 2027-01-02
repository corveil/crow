import CrowCore
import CrowIPC
import CrowPersistence
import Foundation
import Testing
@testable import CrowDaemon

#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

/// crow#1832: picking which machine a new session runs on. The heartbeat's
/// load sample, `machine-set`, and the picker's RPCs (`create-manager` with
/// `host`, `machines-list` with scores, `machines-weight-set`,
/// `machines-picks-get`, `dispatch-send --host auto`), against an in-memory
/// config, a temp `machine.json` and pick log, a scripted transport and a
/// scripted CPU. Nothing reaches the network.
@Suite("Machine picker (crow#1832)")
struct MachinePickerDaemonTests {
    typealias Box = MachineHeartbeatServiceTests.Box
    typealias Transport = MachineHeartbeatServiceTests.Transport
    static let keyA = MachineHeartbeatServiceTests.keyA
    static let keyB = MachineHeartbeatServiceTests.keyB
    static let t0 = Date(timeIntervalSince1970: 1_800_000_000)
    static let miniUID = "BBBB0000-0000-4000-8000-0000000000B1"
    static let gib: Int64 = 1 << 30

    /// This machine's CPU, as the sampler reads it: busy `cpu` of the time.
    /// The sampler's short wait moves the shared clock, as real time would.
    final class Load: @unchecked Sendable {
        private let lock = NSLock()
        let clock: Box<Date>
        private var _cpu: Double
        private var seconds: Double = 0
        private var busySeconds: Double = 0
        init(clock: Box<Date>, cpu: Double) {
            self.clock = clock
            _cpu = cpu
        }
        var cpu: Double {
            get { lock.withLock { _cpu } }
            set { lock.withLock { _cpu = newValue } }
        }

        func sampler() -> HostResourceSampler {
            HostResourceSampler(
                cores: { 8 },
                ticks: {
                    self.lock.withLock {
                        CPUTicks(busy: UInt64(self.busySeconds * 1000), total: UInt64(self.seconds * 1000))
                    }
                },
                memory: { MemoryReading(total: 64 * MachinePickerDaemonTests.gib,
                                        available: 32 * MachinePickerDaemonTests.gib) },
                now: { self.clock.value },
                pause: { s in
                    self.lock.withLock {
                        self.seconds += s
                        self.busySeconds += s * self._cpu
                    }
                    self.clock.value = self.clock.value.addingTimeInterval(s)
                })
        }
    }

    struct Fixture {
        let root: URL
        let config: Box<AppConfig>
        let clock: Box<Date>
        let transport: Transport
        let identity: MachineIdentityStore
        let load: Load
        let picker: MachineHostPicker
        /// The params each call to the plain `create-manager` got.
        let created: Box<[[String: JSONValue]]>
        let createManager: CommandRouter.Handler
        let handlers: [String: CommandRouter.Handler]
        /// Where a dispatched issue would open here, and which repos are
        /// cloned: Acme and every repo unless a test says otherwise.
        let placement: Box<DispatchPlacement>

        var me: String { identity.current().machineID }

        func setPicker(on: Bool) {
            var config = self.config.value
            if on {
                try? ExperimentFlags.startTrial(.machinesPicker, now: Date(), in: &config)
            } else {
                ExperimentFlags.turnOff(.machinesPicker, in: &config)
            }
            self.config.value = config
        }

        func paths() -> [String] { transport.requests.compactMap { $0.url?.path } }

        func body(_ request: URLRequest?) throws -> [String: Any] {
            let data = try #require(request?.httpBody)
            return try #require(try JSONSerialization.jsonObject(with: data) as? [String: Any])
        }

        func picks() -> [MachinePickLogEntry] { picker.log.entries() }
    }

    func fixture(
        cpu: Double = 0.5, pickerOn: Bool = true, answers: [Transport.Answer] = [.status(200, #"{"machines":[]}"#)]
    ) throws -> Fixture {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("machine-picker-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root.appendingPathComponent(".claude"), withIntermediateDirectories: true)
        let identity = MachineIdentityStore(
            url: root.appendingPathComponent("machine.json"), platformUUID: { "TEST-PLATFORM-UUID" }, log: { _ in })
        var config = AppConfig()
        config.workspaces = MachineHeartbeatServiceTests.workspaces()
        // Acme tracks the repo the tests' issues are in.
        if let i = config.workspaces.firstIndex(where: { $0.name == "Acme" }) {
            config.workspaces[i].alwaysInclude = ["acme/widgets"]
        }
        let box = Box(config)
        let placement = Box(DispatchPlacement(workspaceForIssue: { _ in "Acme" }, hasClone: { _, _ in true }))
        let clock = Box(Self.t0)
        let transport = Transport(answers)
        let load = Load(clock: clock, cpu: cpu)
        let picker = MachineHostPicker(
            devRoot: root.path, identity: identity, transport: transport, loadConfig: { _ in box.value },
            resolveSecret: { _ in nil }, sampler: load.sampler(), defaultLabel: { "laptop" },
            defaultAlwaysOn: { false }, agentKinds: { ["claude-code", "codex"] }, now: { clock.value })
        let created = Box<[[String: JSONValue]]>([])
        let original: CommandRouter.Handler = { params in
            created.value.append(params)
            return ["session_id": .string("5E55105E-0000-4000-8000-000000000001"), "name": .string("Manager 2")]
        }
        let route = makeCreateManagerHostRoute(original: original, picker: picker, workspaceContext: { _ in nil })
        let handlers = makeMachineDispatchHandlers(
            identity: identity, service: nil, devRoot: root.path, transport: transport,
            loadConfig: { _ in box.value }, resolveSecret: { _ in nil }, defaultLabel: { "laptop" },
            now: { clock.value }, picker: picker, placement: { _, _ in placement.value })
            .merging(makeMachinePickerHandlers(picker: picker)) { a, _ in a }
        let f = Fixture(
            root: root, config: box, clock: clock, transport: transport, identity: identity, load: load,
            picker: picker, created: created, createManager: route, handlers: handlers, placement: placement)
        if pickerOn { f.setPicker(on: true) }
        return f
    }

    /// A dispatch block that takes every kind of session in Acme.
    static var takesAll: [String: Any] {
        ["enabled": true, "workspaces": ["Acme"], "kinds": ["manager", "work", "explore", "review"]]
    }

    /// One machine as `GET /api/crow/machines` lists it. `dispatch: nil` is a
    /// row with no dispatch block, as Corveil returns every row today.
    static func row(
        _ uid: String = miniUID, label: String = "Mini", online: Bool = true, alwaysOn: Bool = false,
        workspaces: [String] = ["Acme"], agents: [String] = ["claude-code"], cpu: Double? = 0.1,
        sampledAt: Date = t0, dispatch: [String: Any]? = takesAll, sends resources: Bool = true
    ) -> [String: Any] {
        var sample: [String: Any] = [
            "cores": 8, "memory_total_bytes": 64 * gib, "memory_available_bytes": 32 * gib,
            "sampled_at": MachinePicker.rfc3339(sampledAt),
        ]
        if let cpu { sample["cpu_utilization"] = cpu }
        var capabilities: [String: Any] = ["workspaces": workspaces, "agent_kinds": agents]
        if let dispatch { capabilities["dispatch"] = dispatch }
        var row: [String: Any] = [
            "id": UUID().uuidString.lowercased(), "machine_uid": uid, "label": label, "online": online,
            "always_on": alwaysOn, "capabilities": capabilities, "last_seen_at": MachinePicker.rfc3339(sampledAt),
        ]
        // A machine with machines.picker off, or an older Crow, sends none.
        if resources { row["resources"] = sample }
        return row
    }

    /// Opt this machine in to dispatch for every kind of session in Acme,
    /// for `agents` only (empty: any installed).
    func optIn(_ f: Fixture, agents: [String] = []) throws {
        var config = f.config.value
        try ExperimentFlags.startTrial(.machinesDispatch, now: Date(), in: &config)
        try ExperimentFlags.startTrial(.machinesIdentity, now: Date(), in: &config)
        f.config.value = config
        _ = try f.identity.setDispatch(MachineDispatchSettings(
            enabled: true, workspaces: ["Acme"], kinds: [.manager, .work, .explore, .review], agents: agents))
    }

    static func machines(_ rows: [[String: Any]]) -> String {
        let data = try! JSONSerialization.data(withJSONObject: ["machines": rows])
        return String(decoding: data, as: UTF8.self)
    }

    static let queued = #"{"run_id":"0b5c6a52-5f0e-4a43-9a51-6f1f0c2d9e10","status":"queued"}"#

    // MARK: The heartbeat's load sample

    func heartbeat(
        identity: MachineIdentityStore, config: Box<AppConfig>, clock: Box<Date>, transport: Transport,
        sampled: Box<Int>, cpu: Double = 0.25
    ) -> MachineHeartbeatService {
        MachineHeartbeatService(
            devRoot: "/nonexistent", identity: identity, transport: transport,
            loadConfig: { _ in config.value }, resolveSecret: { _ in nil }, now: { clock.value },
            hostFacts: { MachineHostFacts(defaultLabel: "studio", os: "macOS 26.2.0", arch: "arm64", alwaysOn: true) },
            agentKinds: { ["claude-code"] }, crowVersion: { "1.2.3+abc1234" },
            resources: {
                sampled.value += 1
                return HostResources(cores: 8, cpuUtilization: cpu, memoryTotalBytes: 64 * Self.gib,
                                     memoryAvailableBytes: 16 * Self.gib, sampledAt: clock.value)
            },
            log: { _ in })
    }

    @Test func theHeartbeatCarriesThisMachinesLoadOnlyWhileThePickerIsOn() async throws {
        let f = try fixture(pickerOn: false, answers: [.status(200, "{}")])
        try ExperimentFlags.startTrial(.machinesIdentity, now: Date(), in: &f.config.value)
        let sampled = Box(0)
        let service = heartbeat(identity: f.identity, config: f.config, clock: f.clock, transport: f.transport,
                                sampled: sampled)
        await service.tick()
        // Off: no sample is taken and no heartbeat names one.
        #expect(f.transport.requests.count == 2)
        for request in f.transport.requests { #expect(try f.body(request)["resources"] == nil) }
        #expect(sampled.value == 0)

        f.setPicker(on: true)
        f.clock.value = f.clock.value.addingTimeInterval(MachineHeartbeat.interval)
        let mark = f.transport.requests.count
        await service.tick()
        let on = Array(f.transport.requests.dropFirst(mark))
        #expect(on.count == 2)
        for request in on {
            let resources = try #require(try f.body(request)["resources"] as? [String: Any])
            #expect(resources["cores"] as? Int == 8)
            #expect(resources["cpu_utilization"] as? Double == 0.25)
            #expect((resources["memory_total_bytes"] as? NSNumber)?.int64Value == 64 * Self.gib)
            #expect((resources["memory_available_bytes"] as? NSNumber)?.int64Value == 16 * Self.gib)
            #expect(resources["sampled_at"] as? String == MachinePicker.rfc3339(f.clock.value))
        }
        // One sample a pass, whatever the number of destinations.
        #expect(sampled.value == 1)

        f.setPicker(on: false)
        f.clock.value = f.clock.value.addingTimeInterval(MachineHeartbeat.interval)
        let off = f.transport.requests.count
        await service.tick()
        for request in f.transport.requests.dropFirst(off) { #expect(try f.body(request)["resources"] == nil) }
        #expect(sampled.value == 1)
    }

    @Test func aSampleOutOfCorveilsRangeIsClampedNotSentAsIs() async throws {
        let f = try fixture(answers: [.status(200, "{}")])
        try ExperimentFlags.startTrial(.machinesIdentity, now: Date(), in: &f.config.value)
        let service = heartbeat(identity: f.identity, config: f.config, clock: f.clock, transport: f.transport,
                                sampled: Box(0), cpu: 1.4)
        await service.tick()
        let resources = try #require(try f.body(f.transport.requests.first)["resources"] as? [String: Any])
        // Corveil refuses the whole heartbeat for a utilization over 1.
        #expect(resources["cpu_utilization"] as? Double == 1)
    }

    @Test func alwaysOnFollowsTheBatteryUntilItIsSet() async throws {
        let f = try fixture(pickerOn: false, answers: [.status(200, "{}")])
        try ExperimentFlags.startTrial(.machinesIdentity, now: Date(), in: &f.config.value)
        let service = heartbeat(identity: f.identity, config: f.config, clock: f.clock, transport: f.transport,
                                sampled: Box(0))
        await service.tick()
        #expect(try f.body(f.transport.requests.last)["always_on"] as? Bool == true)

        let config = f.config
        let handlers = makeMachineHandlers(
            identity: f.identity, heartbeat: nil, devRoot: "/nonexistent", defaultLabel: { "studio" },
            defaultAlwaysOn: { true }, loadConfig: { _ in config.value })
        var out = try await handlers["machine-get"]!([:])
        #expect(out["always_on"] == .bool(true))
        #expect(out["always_on_source"] == .string("battery"))

        out = try await handlers["machine-set"]!(["always_on": .bool(false)])
        #expect(out["always_on"] == .bool(false))
        #expect(out["always_on_source"] == .string("custom"))
        #expect(f.identity.current().alwaysOn == false)
        f.clock.value = f.clock.value.addingTimeInterval(MachineHeartbeat.interval)
        await service.tick()
        #expect(try f.body(f.transport.requests.last)["always_on"] as? Bool == false)

        for back: JSONValue in [.null, .string("auto")] {
            _ = try await handlers["machine-set"]!(["always_on": .bool(false)])
            out = try await handlers["machine-set"]!(["always_on": back])
            #expect(out["always_on"] == .bool(true))
            #expect(out["always_on_source"] == .string("battery"))
            #expect(f.identity.current().alwaysOn == nil)
        }
        for bad: [String: JSONValue] in [[:], ["always_on": .int(1)], ["always_on": .string("yes")]] {
            await #expect(throws: (any Error).self) { _ = try await handlers["machine-set"]!(bad) }
        }
    }

    // MARK: create-manager --host

    @Test func withoutAHostCreateManagerIsUntouched() async throws {
        for on in [false, true] {
            let f = try fixture(pickerOn: on)
            let params: [String: JSONValue] = ["workspace": .string("Acme"), "name": .string("triage")]
            let out = try await f.createManager(params)
            #expect(out["session_id"] != nil)
            #expect(out["host"] == nil)
            #expect(f.created.value == [params])
            // A blank host is no host.
            _ = try await f.createManager(params.merging(["host": .string("  ")]) { $1 })
            #expect(f.created.value == [params, params])
            #expect(f.transport.requests.isEmpty)
            #expect(f.picks().isEmpty)
        }
    }

    @Test func aHostNeedsThePickerTrialAndIsntTakenOverMCP() async throws {
        let f = try fixture(pickerOn: false)
        do {
            _ = try await f.createManager(["workspace": .string("Acme"), "host": .string("this")])
            Issue.record("host should need machines.picker")
        } catch {
            #expect(error.localizedDescription.contains("crow flag on machines.picker"))
        }
        f.setPicker(on: true)
        await #expect(throws: (any Error).self) {
            _ = try await f.createManager([
                "workspace": .string("Acme"), "host": .string("auto"), "prompt": .string("Hello"),
                "mcp_origin": .object(["kind": .string("stdio"), "tool": .string("create_manager")]),
            ])
        }
        #expect(f.created.value.isEmpty)
        #expect(f.transport.requests.isEmpty)
    }

    @Test func thisMachineStartsItHereAndTheLogSaysSo() async throws {
        let f = try fixture(answers: [.status(200, Self.machines([Self.row()]))])
        let out = try await f.createManager([
            "workspace": .string("acme"), "host": .string("this"), "name": .string("triage"),
        ])
        // The plain create-manager ran, without `host`.
        #expect(f.created.value == [["workspace": .string("acme"), "name": .string("triage")]])
        let host = try #require(out["host"]?.objectValue)
        #expect(host["this_machine"] == .bool(true))
        #expect(host["automatic"] == .bool(false))
        #expect(host["label"] == .string("laptop"))
        // Picked by hand, this machine needs nothing from the gateway: a
        // silent one can't hold up a start here.
        #expect(f.paths().isEmpty)

        let pick = try #require(f.picks().last)
        #expect(f.picks().count == 1)
        #expect(pick.mode == "manual")
        #expect(pick.via == "create-manager")
        #expect(pick.workspace == "Acme")
        #expect(pick.kind == "manager")
        #expect(pick.outcome == "started")
        #expect(pick.sessionID == "5E55105E-0000-4000-8000-000000000001")
        #expect(pick.chosen?.thisMachine == true)
        #expect(pick.candidates.map(\.label) == ["laptop"])
    }

    @Test func automaticSendsItToTheLeastLoadedMachinePinnedThroughDispatch() async throws {
        // This machine at 50% CPU scores 100; the Mini at 10% scores 180.
        let f = try fixture(cpu: 0.5, answers: [.status(200, Self.machines([Self.row()])), .status(201, Self.queued)])
        let out = try await f.createManager([
            "workspace": .string("Acme"), "host": .string("auto"), "prompt": .string("Triage the inbox"),
            "name": .string("triage"),
        ])
        #expect(f.created.value.isEmpty)
        #expect(f.paths() == ["/api/crow/machines", "/api/crow/dispatch"])
        // Both on Acme's own gateway, with its key.
        #expect(f.transport.requests[0].value(forHTTPHeaderField: "Authorization") == "Bearer \(Self.keyB)")
        let send = f.transport.requests[1]
        #expect(send.value(forHTTPHeaderField: "Authorization") == "Bearer \(Self.keyB)")
        let body = try f.body(send)
        #expect(body["target"] as? String == Self.miniUID)
        #expect(body["mode"] as? String == "manager")
        #expect(body["prompt"] as? String == "Triage the inbox")
        #expect(body["workspace"] as? String == "Acme")

        #expect(out["dispatched"] == .bool(true))
        #expect(out["run_id"] == .string("0b5c6a52-5f0e-4a43-9a51-6f1f0c2d9e10"))
        #expect(out["base_url"] == .string("https://corveil.example"))
        let host = try #require(out["host"]?.objectValue)
        #expect(host["label"] == .string("Mini"))
        #expect(host["automatic"] == .bool(true))
        #expect(host["this_machine"] == .bool(false))
        // The Mini names the Manager by its own defaults.
        #expect(out["warning"]?.stringValue?.contains("name") == true)

        let pick = try #require(f.picks().last)
        #expect(pick.mode == "automatic")
        #expect(pick.outcome == "queued")
        #expect(pick.runID == "0b5c6a52-5f0e-4a43-9a51-6f1f0c2d9e10")
        #expect(pick.chosen?.label == "Mini")
        let scores = Dictionary(uniqueKeysWithValues: pick.candidates.map { ($0.label, $0.score ?? -1) })
        #expect(abs((scores["laptop"] ?? 0) - 100) < 0.001)
        #expect(abs((scores["Mini"] ?? 0) - 180) < 0.001)
        #expect(!"\(out)".contains("TESTTESTTEST"))
    }

    @Test(arguments: [(0.1, 0.5, true), (0.5, 0.5, true), (0.9, 0.5, false)])
    func automaticKeepsItHereWhenThisMachineScoresAtLeastAsHigh(here: Double, mini: Double, stays: Bool) async throws {
        let f = try fixture(cpu: here, answers: [
            .status(200, Self.machines([Self.row(cpu: mini)])), .status(201, Self.queued),
        ])
        let out = try await f.createManager([
            "workspace": .string("Acme"), "host": .string("auto"), "prompt": .string("Hello"),
        ])
        #expect(out["host"]?.objectValue?["this_machine"] == .bool(stays))
        #expect(out["host"]?.objectValue?["automatic"] == .bool(true))
        #expect(f.created.value.count == (stays ? 1 : 0))
        #expect(f.paths().count == (stays ? 1 : 2))
    }

    @Test func anAlwaysOnMachineWinsAutomaticWhateverItsScore() async throws {
        let f = try fixture(cpu: 0.1, answers: [
            .status(200, Self.machines([Self.row(alwaysOn: true, cpu: 0.8)])), .status(201, Self.queued),
        ])
        let out = try await f.createManager([
            "workspace": .string("Acme"), "host": .string("auto"), "prompt": .string("Hello"),
        ])
        #expect(out["host"]?.objectValue?["label"] == .string("Mini"))
    }

    @Test func whenNoMachineFitsTheErrorSaysWhyEachWasSkipped() async throws {
        let f = try fixture(cpu: 0.97, answers: [.status(200, Self.machines([Self.row(online: false)]))])
        do {
            _ = try await f.createManager([
                "workspace": .string("Acme"), "host": .string("auto"), "prompt": .string("Hello"),
            ])
            Issue.record("no machine should have fit")
        } catch {
            let message = error.localizedDescription
            #expect(message.contains("laptop (over 95% CPU)"), "\(message)")
            #expect(message.contains("Mini (offline)"), "\(message)")
        }
        #expect(f.created.value.isEmpty)
        #expect(f.paths() == ["/api/crow/machines"])
        let pick = try #require(f.picks().last)
        #expect(pick.outcome == "no_fit")
        #expect(pick.chosen == nil)
        #expect(pick.error?.contains("over 95% CPU") == true)

        // Busy as it is, this machine can still be picked by hand: it starts
        // the session itself, so its load isn't held against you.
        let here = try await f.createManager(["workspace": .string("Acme"), "host": .string("this")])
        #expect(here["host"]?.objectValue?["this_machine"] == .bool(true))
        #expect(f.created.value.count == 1)
    }

    @Test func aGatewayThatDoesntAnswerLeavesThisMachineAsTheOnlyCandidate() async throws {
        let f = try fixture(cpu: 0.5, answers: [.failure(.timedOut)])
        let out = try await f.createManager([
            "workspace": .string("Acme"), "host": .string("auto"), "prompt": .string("Hello"),
        ])
        #expect(out["host"]?.objectValue?["this_machine"] == .bool(true))
        #expect(f.created.value.count == 1)
        // A timeout doesn't read as "no other machines": the reply and the
        // pick log say the others weren't asked, and why.
        let warning = try #require(out["warning"]?.stringValue)
        #expect(warning.hasPrefix("Other machines weren't asked, so Automatic chose among this one alone: "), "\(warning)")
        let pick = try #require(f.picks().last)
        #expect(pick.othersUnasked != nil && warning.hasSuffix(pick.othersUnasked ?? "-"))
        #expect(pick.outcome == "started")
        // And the listing reports it, as the dialog shows it.
        f.transport.script([.failure(.timedOut)])
        let list = try await f.handlers["machines-list"]!(["workspace": .string("Acme"), "mode": .string("manager")])
        #expect((list["errors"]?.arrayValue ?? []).count == 1)
        let summary = try await f.handlers["machines-picks-get"]!([:])
        #expect(summary["others_unasked"] == .int(1))
    }

    @Test(arguments: [
        (URLError.Code.timedOut, true), (.networkConnectionLost, true), (.cannotConnectToHost, false),
    ])
    func aSendCorveilDoesntAnswerSaysWhetherTheManagerMayBeQueued(code: URLError.Code, mayBeQueued: Bool) async throws {
        // The Mini wins; the listing answers, the send doesn't.
        let f = try fixture(cpu: 0.5, answers: [.status(200, Self.machines([Self.row()])), .failure(code)])
        do {
            _ = try await f.createManager([
                "workspace": .string("Acme"), "host": .string("auto"), "prompt": .string("Triage the inbox"),
            ])
            Issue.record("a send with no answer should throw")
        } catch let error as DaemonRPCError {
            // Sent and unanswered, Corveil may have queued it: its own code,
            // which the dialog reads. Never sent, it failed.
            #expect(error.rpcErrorCode == (mayBeQueued ? DaemonRPCError.outcomeUnknownCode : RPCErrorCode.applicationError))
            let message = error.localizedDescription
            #expect(message.contains("may still be queued for Mini: check Mini's sidebar") == mayBeQueued, "\(message)")
            if !mayBeQueued { #expect(message == "https://corveil.example didn't answer: could not connect") }
            let pick = try #require(f.picks().last)
            #expect(pick.chosen?.label == "Mini")
            #expect(pick.outcome == "failed")
            #expect(pick.error == message)
        }
    }

    @Test(arguments: [(502, true), (504, true), (503, false), (500, false)])
    func aSendAProxyAnswersSaysWhetherTheManagerMayBeQueued(status: Int, mayBeQueued: Bool) async throws {
        // A 502 or 504 is a proxy in front of Corveil that lost its answer:
        // Corveil may have queued the run. Corveil's own errors are failures.
        let f = try fixture(cpu: 0.5, answers: [.status(200, Self.machines([Self.row()])), .status(status, "<html></html>")])
        do {
            _ = try await f.createManager([
                "workspace": .string("Acme"), "host": .string("auto"), "prompt": .string("Triage the inbox"),
            ])
            Issue.record("an error reply should throw")
        } catch let error as DaemonRPCError {
            #expect(error.rpcErrorCode == (mayBeQueued ? DaemonRPCError.outcomeUnknownCode : RPCErrorCode.applicationError))
            let message = error.localizedDescription
            let answered = "https://corveil.example answered HTTP \(status)"
            #expect(message == (mayBeQueued
                ? answered + ", so the Manager may still be queued for Mini: check Mini's sidebar before you create another"
                : answered), "\(message)")
            let pick = try #require(f.picks().last)
            #expect(pick.outcome == "failed")
            #expect(pick.error == message)
        }
    }

    @Test func anotherMachineGetsAFirstMessageItsPolicyTakes() async throws {
        // A brief with Windows and old Mac line endings, and text pasted with
        // Unicode line and paragraph separators (a text box keeps those): the
        // Mini's dispatch policy refuses each, so it gets newlines.
        let rows = Self.machines([Self.row()])
        let f = try fixture(cpu: 0.5, answers: [.status(200, rows), .status(201, Self.queued)])
        let lineSeparator = String(Unicode.Scalar(0x2028)!), paragraphSeparator = String(Unicode.Scalar(0x2029)!)
        let brief = "line one\r\nline two\rline three" + lineSeparator + "line four" + paragraphSeparator + "line five"
        #expect(MCPSpawnGuard.promptProblem(brief) != nil)
        _ = try await f.createManager([
            "workspace": .string("Acme"), "host": .string("auto"), "prompt": .string(brief),
        ])
        let sent = try #require(try f.body(f.transport.requests.last)["prompt"] as? String)
        #expect(sent == "line one\nline two\nline three\nline four\nline five")
        #expect(MCPSpawnGuard.promptProblem(sent) == nil)
        #expect(MachineHostPicker.dispatchPrompt("café 👩‍💻\ttab") == "café 👩‍💻\ttab")

        // Any other control character it refuses is refused here, with its
        // words, and nothing is queued.
        f.transport.script([.status(200, rows)])
        let escape = String(UnicodeScalar(UInt8(27)))
        do {
            _ = try await f.createManager([
                "workspace": .string("Acme"), "host": .string("Mini"), "prompt": .string("Hello" + escape + "[31m"),
            ])
            Issue.record("a first message the Mini would refuse should be refused here")
        } catch {
            #expect(error.localizedDescription
                == "Mini would refuse it: prompt can't contain control characters other than newlines and tabs")
        }
        #expect(f.paths().last == "/api/crow/machines")
        let pick = try #require(f.picks().last)
        #expect(pick.chosen?.label == "Mini")
        #expect(pick.outcome == "failed")
    }

    @Test func automaticDoesntKeepAManagerHereForAnAgentThatIsntInstalledHere() async throws {
        // This machine has Claude Code and Codex, at 10% CPU; the confirmed
        // Mini has Cursor, at 60%. create-manager here would start its
        // default agent instead of Cursor.
        let rows = Self.machines([Self.row(agents: ["cursor"], cpu: 0.6)])
        let f = try fixture(cpu: 0.1, answers: [.status(200, rows), .status(200, rows), .status(201, Self.queued)])
        let list = try await f.handlers["machines-list"]!([
            "workspace": .string("Acme"), "mode": .string("manager"), "agent": .string("cursor"),
        ])
        let here = (list["machines"]?.arrayValue ?? []).compactMap(\.objectValue).first { $0["this_machine"] == .bool(true) }
        #expect(here?["skip"] == .string("agent_missing"))
        #expect(here?["pickable"] == .bool(true))
        #expect(list["auto"]?.objectValue?["label"] == .string("Mini"))

        let out = try await f.createManager([
            "workspace": .string("Acme"), "host": .string("auto"), "agent_kind": .string("cursor"),
            "prompt": .string("Triage the inbox"),
        ])
        #expect(f.created.value.isEmpty)
        #expect(try f.body(f.transport.requests.last)["target"] as? String == Self.miniUID)
        #expect(out["host"]?.objectValue?["label"] == .string("Mini"))
    }

    @Test func aMachinePickedByHandMustBeAbleToTakeIt() async throws {
        let rows = Self.machines([
            Self.row(), Self.row("CCCC0000-0000-4000-8000-0000000000C1", label: "Tower", workspaces: ["Corveil"]),
        ])
        let f = try fixture(answers: [.status(200, rows)])
        let refused: [(params: [String: JSONValue], says: String)] = [
            (["host": .string("Tower"), "prompt": .string("Hello")], "Tower can't take it: workspace missing"),
            // Another machine needs a first message: Corveil queues none without.
            (["host": .string("mini")], "Mini can't take it: needs a first message"),
            (["host": .string("Nope"), "prompt": .string("Hello")], "no machine named Nope"),
        ]
        for (params, says) in refused {
            do {
                _ = try await f.createManager(params.merging(["workspace": .string("Acme")]) { $1 })
                Issue.record("\(params) should have been refused")
            } catch {
                #expect(error.localizedDescription.contains(says), "\(error.localizedDescription)")
            }
        }
        #expect(f.paths().allSatisfy { $0 == "/api/crow/machines" })
        #expect(f.created.value.isEmpty)
        #expect(f.picks().count == refused.count)
        #expect(f.picks().allSatisfy { $0.outcome == "no_fit" && $0.mode == "manual" })

        // Manual only keeps it out of Automatic's picks, not out of yours,
        // and the Mini's id in any case reaches it as registered.
        _ = try await f.handlers["machines-weight-set"]!([
            "machine": .string(Self.miniUID), "weight": .string("manual"),
        ])
        f.transport.script([.status(200, rows), .status(201, Self.queued)])
        let out = try await f.createManager([
            "workspace": .string("Acme"), "host": .string(Self.miniUID.lowercased()), "prompt": .string("Hello"),
        ])
        #expect(out["host"]?.objectValue?["label"] == .string("Mini"))
        #expect(try f.body(f.transport.requests.last)["target"] as? String == Self.miniUID)
    }

    // MARK: machines-list

    @Test func machinesListScoresEachMachineAndNamesAutomaticsPick() async throws {
        let f = try fixture(cpu: 0.5)
        f.transport.script([.status(200, Self.machines([Self.row(f.me, label: "laptop"), Self.row()]))])
        let out = try await f.handlers["machines-list"]!(["workspace": .string("Acme"), "mode": .string("manager")])
        let rows = (out["machines"]?.arrayValue ?? []).compactMap(\.objectValue)
        #expect(rows.count == 2)
        let here = try #require(rows.first { $0["this_machine"] == .bool(true) })
        // This machine is scored from its own sample, not the row Corveil keeps.
        #expect(here["cpu"] == .double(0.5))
        #expect(here["score"] == .double(100))
        #expect(here["pickable"] == .bool(true))
        let mini = try #require(rows.first { $0["label"] == .string("Mini") })
        #expect(mini["cpu"] == .double(0.1))
        #expect(mini["free_memory"] == .double(0.5))
        #expect(mini["cores"] == .int(8))
        #expect(mini["weight"] == .string("normal"))
        #expect(mini["weight_value"] == .int(50))
        #expect(mini["score"] == .double(180))
        #expect(mini["skip"] == .null)
        #expect(out["auto"]?.objectValue?["label"] == .string("Mini"))
        #expect(out["flag"]?.objectValue?["on"] == .bool(true))
        // Only Acme's gateway was asked.
        #expect(f.transport.requests.map { $0.value(forHTTPHeaderField: "Authorization") } == ["Bearer \(Self.keyB)"])

        // Without a first message, the Mini can't take a Manager.
        let bare = try await f.handlers["machines-list"]!([
            "workspace": .string("Acme"), "mode": .string("manager"), "has_prompt": .bool(false),
        ])
        let skipped = (bare["machines"]?.arrayValue ?? []).compactMap(\.objectValue).first { $0["label"] == .string("Mini") }
        #expect(skipped?["skip"] == .string("needs_prompt"))
        #expect(skipped?["skip_text"] == .string("needs a first message"))
        #expect(skipped?["pickable"] == .bool(false))
        #expect(bare["auto"]?.objectValue?["this_machine"] == .bool(true))

        // The flag off: the listing as before, no score.
        f.setPicker(on: false)
        let plain = try await f.handlers["machines-list"]!([:])
        #expect(plain["flag"] == nil)
        #expect((plain["machines"]?.arrayValue ?? []).allSatisfy { $0.objectValue?["score"] == nil })
    }

    @Test func machinesListShowsThisMachineEvenWhenNoGatewayKnowsIt() async throws {
        let f = try fixture(cpu: 0.2)
        f.config.value.workspaces = []
        let out = try await f.handlers["machines-list"]!([:])
        let rows = (out["machines"]?.arrayValue ?? []).compactMap(\.objectValue)
        #expect(rows.count == 1)
        #expect(rows.first?["this_machine"] == .bool(true))
        #expect(rows.first?["registered"] == .bool(false))
        #expect(rows.first?["cpu"] == .double(0.2))
        #expect(out["warning"]?.stringValue?.contains("only this machine is listed") == true)
    }

    // MARK: machines-list with sessions (the Machines page)

    static let fleetPath = "/api/crow/fleet"

    /// One gateway that knows this machine and the Mini, and what the Mini runs.
    func sessionsFixture(pickerOn: Bool, fleetOn: Bool = true) throws -> Fixture {
        let f = try fixture(pickerOn: pickerOn)
        f.config.value.workspaces = f.config.value.workspaces.filter { $0.name == "Acme" }
        if fleetOn {
            try ExperimentFlags.startTrial(.machinesIdentity, now: Date(), in: &f.config.value)
            try ExperimentFlags.startTrial(.machinesFleet, now: Date(), in: &f.config.value)
        }
        var mini = Self.row()
        mini["id"] = "R1"
        f.transport.answer(path: "/api/crow/machines", with: .status(200, Self.machines([Self.row(f.me, label: "laptop"), mini])))
        f.transport.answer(path: Self.fleetPath, with: .status(200, #"""
        {"machines":[{"id":"r1","is_yours":true,"sessions":[
          {"session_uid":"S1","name":"nightly-import","activity":"working","last_user_message":"secret"}]}]}
        """#))
        return f
    }

    static func rows(_ out: [String: JSONValue]) -> [String: [String: JSONValue]] {
        Dictionary(uniqueKeysWithValues: (out["machines"]?.arrayValue ?? []).compactMap(\.objectValue)
            .compactMap { row in row["label"]?.stringValue.map { ($0, row) } })
    }

    @Test(arguments: [true, false])
    func sessionsAreAddedToEachMachinesRow(pickerOn: Bool) async throws {
        let f = try sessionsFixture(pickerOn: pickerOn)
        let out = try await f.handlers["machines-list"]!(["sessions": .bool(true)])
        let rows = Self.rows(out)
        #expect(rows["Mini"]?["sessions"] == .array([.object([
            "id": .string("S1"), "name": .string("nightly-import"), "activity": .string("working"),
        ])]))
        #expect(rows["laptop"]?["sessions"] == .array([]))
        #expect(out["sessions_flag"]?.objectValue?["on"] == .bool(true))
        #expect(out["sessions_errors"] == .array([]))
        #expect(rows["Mini"]?["score"] != nil || !pickerOn)
        #expect(f.paths().sorted() == [Self.fleetPath, "/api/crow/machines"])
    }

    @Test(arguments: [true, false])
    func sessionsACorveilWontGiveAreNullWithTheReason(pickerOn: Bool) async throws {
        let f = try sessionsFixture(pickerOn: pickerOn)
        f.transport.answer(path: Self.fleetPath, with: .status(403, #"{"error":{"message":"Not for this key","type":"forbidden"}}"#))
        let out = try await f.handlers["machines-list"]!(["sessions": .bool(true)])
        #expect(Self.rows(out)["Mini"]?["sessions"] == .null)
        let error = out["sessions_errors"]?.arrayValue?.first?.objectValue
        #expect(error?["base_url"] == .string("https://corveil.example"))
        #expect(error?["error"]?.stringValue?.contains("Not for this key") == true)
        // The machines themselves were read.
        #expect(out["errors"] == .array([]))

        // Off for the org: the switch it names is the sessions' own.
        f.transport.answer(path: Self.fleetPath, with: .status(403, MachineHeartbeatServiceTests.featureDisabled))
        let off = try await f.handlers["machines-list"]!(["sessions": .bool(true)])
        #expect(off["sessions_errors"]?.arrayValue?.first?.objectValue?["error"]?.stringValue?.contains("crow_fleet") == true)
    }

    @Test(arguments: [true, false])
    func sessionsAreReadOnlyWhenAskedForAndWhileTheFleetFlagIsOn(pickerOn: Bool) async throws {
        let off = try sessionsFixture(pickerOn: pickerOn, fleetOn: false)
        let out = try await off.handlers["machines-list"]!(["sessions": .bool(true)])
        #expect(out["sessions_flag"]?.objectValue?["on"] == .bool(false))
        #expect(Self.rows(out)["Mini"] != nil && Self.rows(out)["Mini"]?["sessions"] == nil)
        #expect(!off.paths().contains(Self.fleetPath))

        let on = try sessionsFixture(pickerOn: pickerOn)
        let plain = try await on.handlers["machines-list"]!([:])
        #expect(plain["sessions_flag"] == nil && Self.rows(plain)["Mini"]?["sessions"] == nil)
        #expect(!on.paths().contains(Self.fleetPath))

        for bad: [String: JSONValue] in [["sessions": .string("yes")], ["sessions": .bool(true), "workspace": .string("Acme")]] {
            await #expect(throws: (any Error).self) { _ = try await on.handlers["machines-list"]!(bad) }
        }
    }

    // MARK: Weights and the pick log

    @Test func weightsAreSetPerMachineAndSteerAutomatic() async throws {
        let rows = Self.machines([Self.row()])
        let f = try fixture(cpu: 0.5, answers: [.status(200, rows)])
        var out = try await f.handlers["machines-weight-set"]!(["machine": .string("this"), "weight": .string("prefer")])
        #expect(out["machine_uid"] == .string(f.me.lowercased()))
        #expect(out["weight_value"] == .int(100))
        #expect(f.identity.current().weight(for: f.me) == .prefer)
        #expect(f.transport.requests.isEmpty)

        // A label is looked up on the gateways.
        out = try await f.handlers["machines-weight-set"]!(["machine": .string("mini"), "weight": .string("less-often")])
        #expect(out["machine_uid"] == .string(Self.miniUID.lowercased()))
        #expect(out["label"] == .string("Mini"))
        #expect(out["weights"]?.objectValue?.count == 2)
        #expect(f.identity.current().weight(for: Self.miniUID) == .less)

        // Preferred, this machine at 50% (200) now beats the Mini at 10% (90).
        let list = try await f.handlers["machines-list"]!(["workspace": .string("Acme")])
        #expect(list["auto"]?.objectValue?["this_machine"] == .bool(true))

        // Normal is the default: it leaves no entry behind.
        _ = try await f.handlers["machines-weight-set"]!(["machine": .string(Self.miniUID), "weight": .string("normal")])
        #expect(f.identity.current().weights?[Self.miniUID.lowercased()] == nil)

        for bad: [String: JSONValue] in [
            ["machine": .string("this"), "weight": .string("high")],
            ["weight": .string("prefer")],
            ["machine": .string("Nope"), "weight": .string("prefer")],
        ] {
            await #expect(throws: (any Error).self) { _ = try await f.handlers["machines-weight-set"]!(bad) }
        }
    }

    @Test func picksAreSummedOverTheDaysAsked() async throws {
        let f = try fixture(cpu: 0.5, answers: [.status(200, Self.machines([Self.row()])), .status(201, Self.queued)])
        _ = try await f.createManager(["workspace": .string("Acme"), "host": .string("auto"), "prompt": .string("Hi")])
        f.transport.script([.status(200, Self.machines([Self.row()]))])
        _ = try await f.createManager(["workspace": .string("Acme"), "host": .string("this")])

        var out = try await f.handlers["machines-picks-get"]!(["days": .int(7)])
        #expect(out["total"] == .int(2))
        #expect(out["automatic"] == .int(1))
        #expect(out["manual"] == .int(1))
        let machines = (out["machines"]?.arrayValue ?? []).compactMap(\.objectValue)
        #expect(Set(machines.compactMap { $0["label"]?.stringValue }) == ["Mini", "laptop"])
        #expect(machines.allSatisfy { $0["share"] == .double(0.5) })
        #expect(out["log"] == .string(f.picker.log.url.path))
        #expect(f.picker.log.url.path.hasSuffix(".claude/machine-picks.jsonl"))

        f.clock.value = f.clock.value.addingTimeInterval(8 * 86_400)
        out = try await f.handlers["machines-picks-get"]!([:])
        #expect(out["days"] == .int(7))
        #expect(out["total"] == .int(0))
        for days in [0, 366] {
            await #expect(throws: (any Error).self) {
                _ = try await f.handlers["machines-picks-get"]!(["days": .int(days)])
            }
        }
    }

    // MARK: Matching what Create and dispatch will do

    @Test func automaticDoesntSendAManagerToAMachineWhoseOptInIsUnknown() async throws {
        // The always-on Mini would win every time, but Corveil doesn't say
        // whether it takes dispatch: if not, it never polls and nothing starts.
        let unknown = Self.machines([Self.row(alwaysOn: true, cpu: 0.9, dispatch: nil)])
        let f = try fixture(cpu: 0.1, answers: [.status(200, unknown)])
        let out = try await f.createManager([
            "workspace": .string("Acme"), "host": .string("auto"), "prompt": .string("Hello"),
        ])
        #expect(out["host"]?.objectValue?["this_machine"] == .bool(true))
        #expect(f.created.value.count == 1)
        #expect(f.paths() == ["/api/crow/machines"])
        #expect(f.picks().last?.candidates.first { $0.label == "Mini" }?.skip == "dispatch_unconfirmed")

        // The listing the dialog reads says the same.
        f.transport.script([.status(200, unknown)])
        let list = try await f.handlers["machines-list"]!(["workspace": .string("Acme"), "mode": .string("manager")])
        #expect(list["auto"]?.objectValue?["this_machine"] == .bool(true))
        // And which machine it passed over for that, so the dialog can say why.
        #expect(list["best_unconfirmed"]?.objectValue?["label"] == .string("Mini"))
        let mini = (list["machines"]?.arrayValue ?? []).compactMap(\.objectValue).first { $0["label"] == .string("Mini") }
        #expect(mini?["skip"] == .string("dispatch_unconfirmed"))
        #expect(mini?["skip_text"] == .string("dispatch not confirmed"))
        #expect(mini?["pickable"] == .bool(true))

        // Picked by hand it goes, and the reply says how to see whether it was taken.
        f.transport.script([.status(200, unknown), .status(201, Self.queued)])
        let sent = try await f.createManager([
            "workspace": .string("Acme"), "host": .string("Mini"), "prompt": .string("Hello"),
        ])
        #expect(sent["dispatched"] == .bool(true))
        let warning = sent["warning"]?.stringValue ?? ""
        #expect(warning.contains("Corveil doesn't say whether Mini takes dispatch"), "\(warning)")
        #expect(warning.contains("crow dispatch-status 0b5c6a52-5f0e-4a43-9a51-6f1f0c2d9e10"), "\(warning)")
    }

    @Test func withoutAFirstMessageTheListingSaysWhatCreateWillDo() async throws {
        // This machine is busy; the Mini is free but needs a first message.
        let rows = Self.machines([Self.row()])
        let f = try fixture(cpu: 0.97, answers: [.status(200, rows)])
        let bare = try await f.handlers["machines-list"]!([
            "workspace": .string("Acme"), "mode": .string("manager"), "has_prompt": .bool(false),
        ])
        #expect(bare["auto"] == .null)
        let says = try #require(bare["auto_error"]?.stringValue)
        #expect(says.contains("laptop (over 95% CPU)") && says.contains("Mini (needs a first message)"), "\(says)")

        // Create with no first message fails for the same reason.
        f.transport.script([.status(200, rows)])
        do {
            _ = try await f.createManager(["workspace": .string("Acme"), "host": .string("auto")])
            Issue.record("no machine should have fit")
        } catch {
            #expect(error.localizedDescription.contains(says), "\(error.localizedDescription)")
        }

        // A first message over Corveil's 16 KB can't go to the Mini either.
        f.transport.script([.status(200, rows)])
        let long = try await f.handlers["machines-list"]!([
            "workspace": .string("Acme"), "mode": .string("manager"), "has_prompt": .bool(true),
            "prompt_bytes": .int(MachinePicker.dispatchPromptMaxBytes + 1),
        ])
        let mini = (long["machines"]?.arrayValue ?? []).compactMap(\.objectValue).first { $0["label"] == .string("Mini") }
        #expect(mini?["skip"] == .string("prompt_too_long"))
        #expect(mini?["pickable"] == .bool(false))
        f.transport.script([.status(200, rows)])
        let tooLong = String(repeating: "x", count: MachinePicker.dispatchPromptMaxBytes + 1)
        do {
            _ = try await f.createManager([
                "workspace": .string("Acme"), "host": .string("Mini"), "prompt": .string(tooLong),
            ])
            Issue.record("the Mini can't take a first message over 16 KB")
        } catch {
            #expect(error.localizedDescription.contains("Mini can't take it: first message over 16 KB"))
        }
        #expect(f.paths().allSatisfy { $0 == "/api/crow/machines" })
        await #expect(throws: (any Error).self) {
            _ = try await f.handlers["machines-list"]!(["workspace": .string("Acme"), "prompt_bytes": .int(-1)])
        }
    }

    @Test func machinesListForADispatchModeNamesWhatDispatchPicks() async throws {
        // This machine is idle but not opted in to dispatch; the Mini at 60% is.
        let f = try fixture(cpu: 0.0)
        let rows = Self.machines([Self.row(f.me, label: "laptop", cpu: 0.0), Self.row(cpu: 0.6)])
        f.transport.script([.status(200, rows)])
        let list = try await f.handlers["machines-list"]!(["workspace": .string("Acme"), "mode": .string("work")])
        let here = (list["machines"]?.arrayValue ?? []).compactMap(\.objectValue).first { $0["this_machine"] == .bool(true) }
        #expect(here?["skip"] == .string("dispatch_off"))
        #expect(here?["pickable"] == .bool(false))
        #expect(list["auto"]?.objectValue?["label"] == .string("Mini"))

        f.transport.script([.status(200, rows), .status(201, Self.queued)])
        _ = try await f.handlers["dispatch-send"]!([
            "workspace": .string("Acme"), "url": .string("https://github.com/acme/widgets/issues/3"),
        ])
        #expect(try f.body(f.transport.requests.last)["target"] as? String == Self.miniUID)

        // Opted in, this machine wins both.
        try optIn(f)
        f.transport.script([.status(200, rows)])
        let opted = try await f.handlers["machines-list"]!(["workspace": .string("Acme"), "mode": .string("work")])
        #expect(opted["auto"]?.objectValue?["this_machine"] == .bool(true))
        f.transport.script([.status(200, rows), .status(201, Self.queued)])
        _ = try await f.handlers["dispatch-send"]!([
            "workspace": .string("Acme"), "url": .string("https://github.com/acme/widgets/issues/4"),
        ])
        #expect(try f.body(f.transport.requests.last)["target"] as? String == f.me)

        // A Manager starts here without dispatch: there the opt-in doesn't count.
        try f.identity.setDispatch(nil)
        f.transport.script([.status(200, rows)])
        let manager = try await f.handlers["machines-list"]!(["workspace": .string("Acme"), "mode": .string("manager")])
        #expect(manager["auto"]?.objectValue?["this_machine"] == .bool(true))
    }

    @Test func dispatchAutoLeavesARunNoMachineIsConfirmedForToCorveil() async throws {
        // This machine isn't opted in; the Mini's opt-in is unknown.
        let f = try fixture(cpu: 0.0)
        let rows = Self.machines([Self.row(f.me, label: "laptop", cpu: 0.0), Self.row(cpu: 0.2, dispatch: nil)])
        f.transport.script([.status(200, rows)])
        let list = try await f.handlers["machines-list"]!(["workspace": .string("Acme"), "mode": .string("work")])
        #expect(list["auto"] == .null)
        #expect(list["auto_routing"] == .string("corveil"))
        #expect(list["auto_error"] == nil)

        // Not pinned to the Mini: Corveil's own routing, as before the picker.
        f.transport.script([.status(200, rows), .status(201, Self.queued)])
        let out = try await f.handlers["dispatch-send"]!([
            "workspace": .string("Acme"), "url": .string("https://github.com/acme/widgets/issues/5"),
        ])
        #expect(try f.body(f.transport.requests.last)["target"] as? String == "auto")
        #expect(out["routing"] == .string("corveil"))
        #expect(out["host"] == nil)
        #expect(out["best_unconfirmed"]?.objectValue?["label"] == .string("Mini"))
        #expect(out["warning"]?.stringValue?.contains("Corveil routes it") == true)
        let pick = try #require(f.picks().last)
        #expect(pick.outcome == "queued")
        #expect(pick.chosen == nil)
        #expect(pick.runID == "0b5c6a52-5f0e-4a43-9a51-6f1f0c2d9e10")
        let summary = try await f.handlers["machines-picks-get"]!([:])
        #expect(summary["corveil_routed"] == .int(1))
        #expect(summary["no_fit"] == .int(0))

        // Left to Corveil and the send fails: a failed send, not a pick no
        // machine could take.
        f.transport.script([.status(200, rows), .status(500, #"{"error":"internal error"}"#)])
        await #expect(throws: (any Error).self) {
            try await f.handlers["dispatch-send"]!([
                "workspace": .string("Acme"), "url": .string("https://github.com/acme/widgets/issues/6"),
            ])
        }
        #expect(f.picks().last?.outcome == "failed")
        let after = try await f.handlers["machines-picks-get"]!([:])
        #expect(after["corveil_routed"] == .int(1))
        #expect(after["no_fit"] == .int(0))
        #expect(after["failed"] == .int(1))
    }

    @Test func anOptedInSenderDoesntKeepARunAnUnconfirmedMachineWouldWin() async throws {
        // This machine takes dispatch but is at 90%; the always-on Mini is
        // idle, its opt-in unreported, as every row from Corveil is today.
        // Pinning to this machine would take the Mini away from `auto`.
        let f = try fixture(cpu: 0.9)
        try optIn(f)
        let rows = Self.machines([
            Self.row(f.me, label: "laptop", cpu: 0.9), Self.row(alwaysOn: true, cpu: 0.0, dispatch: nil),
        ])
        f.transport.script([.status(200, rows)])
        let list = try await f.handlers["machines-list"]!(["workspace": .string("Acme"), "mode": .string("work")])
        #expect(list["auto"] == .null)
        #expect(list["auto_routing"] == .string("corveil"))
        #expect(list["best_unconfirmed"]?.objectValue?["label"] == .string("Mini"))

        f.transport.script([.status(200, rows), .status(201, Self.queued)])
        let out = try await f.handlers["dispatch-send"]!([
            "workspace": .string("Acme"), "url": .string("https://github.com/acme/widgets/issues/6"),
        ])
        #expect(try f.body(f.transport.requests.last)["target"] as? String == "auto")
        #expect(out["routing"] == .string("corveil"))
        let warning = out["warning"]?.stringValue ?? ""
        #expect(warning.contains("Mini ranks best, but Corveil doesn't report whether it takes dispatch"), "\(warning)")
        #expect(warning.contains("laptop (this machine) included"), "\(warning)")
        #expect(f.picks().last?.outcome == "queued" && f.picks().last?.chosen == nil)

        // When this machine would win anyway, the run is pinned to it, with nothing to say.
        let idle = try fixture(cpu: 0.0)
        try optIn(idle)
        let behind = Self.machines([Self.row(idle.me, label: "laptop", cpu: 0.0), Self.row(cpu: 0.9, dispatch: nil)])
        idle.transport.script([.status(200, behind), .status(201, Self.queued)])
        let pinned = try await idle.handlers["dispatch-send"]!([
            "workspace": .string("Acme"), "url": .string("https://github.com/acme/widgets/issues/7"),
        ])
        #expect(try idle.body(idle.transport.requests.last)["target"] as? String == idle.me)
        #expect(pinned["routing"] == nil)
        #expect(pinned["warning"] == nil)
        #expect(pinned["best_unconfirmed"] == nil)
    }

    @Test(arguments: [true, false])
    func aMachineThatSendsNoLoadIsntLostToAutoEither(senderOptedIn: Bool) async throws {
        // The Mini is online and always-on, but sends no load (its own
        // machines.picker is off, or it runs an older Crow), and Corveil
        // doesn't report its opt-in. With the trial off, `auto` could reach it.
        let f = try fixture(cpu: 0.9)
        if senderOptedIn { try optIn(f) }
        let rows = Self.machines([
            Self.row(f.me, label: "laptop", cpu: 0.9), Self.row(alwaysOn: true, dispatch: nil, sends: false),
        ])
        f.transport.script([.status(200, rows)])
        let list = try await f.handlers["machines-list"]!(["workspace": .string("Acme"), "mode": .string("work")])
        let mini = (list["machines"]?.arrayValue ?? []).compactMap(\.objectValue).first { $0["label"] == .string("Mini") }
        // What the operator sees: no load sample, and the opt-in unknown.
        #expect(mini?["skip"] == .string("no_sample"))
        #expect(mini?["skip_text"] == .string("no load sample"))
        #expect(mini?["dispatch_confirmed"] == .bool(false))
        #expect(list["auto"] == .null)
        #expect(list["auto_routing"] == .string("corveil"))
        #expect(list["auto_error"] == nil)
        let best = list["best_unconfirmed"]?.objectValue
        #expect(best?["label"] == .string("Mini") && best?["sampled"] == .bool(false))

        // Neither pinned to this machine nor refused: left to Corveil.
        f.transport.script([.status(200, rows), .status(201, Self.queued)])
        let out = try await f.handlers["dispatch-send"]!([
            "workspace": .string("Acme"), "url": .string("https://github.com/acme/widgets/issues/8"),
        ])
        #expect(try f.body(f.transport.requests.last)["target"] as? String == "auto")
        #expect(out["routing"] == .string("corveil"))
        let warning = out["warning"]?.stringValue ?? ""
        #expect(warning.contains("Mini may rank best (it sends no fresh load sample"), "\(warning)")
        #expect(warning.contains("laptop (this machine) included") == senderOptedIn, "\(warning)")
    }

    @Test func dispatchAutoDoesntPinARunToThisMachineWhenItsOwnOptInRefusesTheAgent() async throws {
        // This machine is idle and opted in, but for Claude Code only
        // (`--agents claude-code`); the confirmed Mini has Codex, at 60% CPU.
        let f = try fixture(cpu: 0.0)
        try optIn(f, agents: ["claude-code"])
        let rows = Self.machines([
            Self.row(f.me, label: "laptop", cpu: 0.0), Self.row(agents: ["codex"], cpu: 0.6),
        ])
        // The listing scores this machine as dispatch does for work, explore
        // and review (`--mode manager` is a Manager started here).
        f.transport.script([.status(200, rows)])
        let list = try await f.handlers["machines-list"]!([
            "workspace": .string("Acme"), "mode": .string("work"), "agent": .string("codex"),
        ])
        let here = (list["machines"]?.arrayValue ?? []).compactMap(\.objectValue).first { $0["this_machine"] == .bool(true) }
        #expect(here?["skip"] == .string("refused_here"))
        #expect(here?["refusal"] == .string("this machine doesn't take dispatched sessions for agent \"codex\""))
        #expect(list["auto"]?.objectValue?["label"] == .string("Mini"))

        f.transport.script([.status(200, rows), .status(201, Self.queued)])
        let out = try await f.handlers["dispatch-send"]!([
            "workspace": .string("Acme"), "prompt": .string("Triage the inbox"), "agent": .string("codex"),
        ])
        #expect(try f.body(f.transport.requests.last)["target"] as? String == Self.miniUID)
        #expect(out["host"]?.objectValue?["label"] == .string("Mini"))
        #expect(f.picks().last?.candidates.first { $0.thisMachine }?.skip == "refused_here")

        // Claude Code, which this machine takes, still goes to the idle one.
        f.transport.script([.status(200, rows), .status(201, Self.queued)])
        _ = try await f.handlers["dispatch-send"]!([
            "workspace": .string("Acme"), "prompt": .string("Triage the inbox"), "agent": .string("claude-code"),
        ])
        #expect(try f.body(f.transport.requests.last)["target"] as? String == f.me)
    }

    @Test func theListingChecksThisMachinesAgentAsThePolicyDoes() throws {
        let any = MachineDispatchSettings(enabled: true, workspaces: ["Acme"], kinds: [.manager, .work, .explore, .review])
        var onlyClaude = any
        onlyClaude.agents = ["claude-code"]
        var config = AppConfig()
        func refusal(_ agent: String, _ mode: MachineDispatchMode, ticketless: Bool = false,
                     _ settings: MachineDispatchSettings) -> String? {
            MachineDispatchPolicy.agentRefusal(agent, mode: mode, ticketless: ticketless, settings: settings, config: config)
        }
        // A manager run may name any agent the list lets in.
        #expect(refusal("codex", .manager, any) == nil)
        #expect(refusal("codex", .manager, onlyClaude) == "this machine doesn't take dispatched sessions for agent \"codex\"")
        // start-review picks a review's agent itself.
        #expect(refusal("claude-code", .review, any) == MachineDispatchPolicy.reviewAgentReason)
        // Work and explore take only the agent started here; ticketless work, Claude Code.
        #expect(refusal("claude-code", .work, any) == nil)
        #expect(refusal("codex", .explore, any)
            == "this machine starts explore sessions with claude-code; only a manager run can name its agent")
        config.agentsByKind[SessionKind.work.rawValue] = AgentKind(rawValue: "codex")
        #expect(refusal("codex", .work, any) == nil)
        #expect(refusal("codex", .work, ticketless: true, any)
            == "this machine starts ticketless work sessions with claude-code; only a manager run can name its agent")
    }

    @Test(arguments: [
        ("ticketless", ["prompt": "Fix the flaky test", "repo": "acme/widgets"], "which is off for work sessions on this machine"),
        ("untracked repo", ["url": "https://github.com/other/thing/issues/1"], "isn't tracked by workspace \"Acme\""),
        ("not cloned here", ["url": "https://github.com/acme/widgets/issues/9"], "wouldn't open in workspace \"Acme\""),
    ])
    func dispatchAutoAsksThisMachinesOwnPolicyBeforePinningARunHere(
        _ name: String, _ params: [String: String], _ refusal: String
    ) async throws {
        // This machine is opted in and idle; the confirmed Mini is at 60% CPU.
        let f = try fixture(cpu: 0.0)
        try optIn(f)
        if name == "not cloned here" {
            // The issue's repo is cloned in no workspace here (it may be on the Mini).
            f.placement.value = DispatchPlacement(workspaceForIssue: { _ in nil }, hasClone: { _, _ in false })
        }
        let rows = Self.machines([Self.row(f.me, label: "laptop", cpu: 0.0), Self.row(cpu: 0.6)])
        var send: [String: JSONValue] = ["workspace": .string("Acme")]
        for (key, value) in params { send[key] = .string(value) }

        f.transport.script([.status(200, rows), .status(201, Self.queued)])
        let out = try await f.handlers["dispatch-send"]!(send)
        #expect(try f.body(f.transport.requests.last)["target"] as? String == Self.miniUID, "\(name)")
        #expect(out["host"]?.objectValue?["label"] == .string("Mini"))
        let here = try #require(f.picks().last?.candidates.first { $0.thisMachine })
        #expect(here.skip == "refused_here")

        // With nowhere else to go, nothing is sent, and the error says why in the policy's words.
        f.transport.script([.status(200, Self.machines([Self.row(f.me, label: "laptop", cpu: 0.0),
                                                       Self.row(online: false)]))])
        do {
            _ = try await f.handlers["dispatch-send"]!(send)
            Issue.record("\(name): sent")
        } catch {
            let message = error.localizedDescription
            #expect(message.contains("laptop (") && message.contains(refusal), "\(message)")
            #expect(message.contains("Nothing was sent"), "\(message)")
        }
    }

    @Test func aRunThisMachinesPolicyTakesIsStillPinnedHere() async throws {
        let f = try fixture(cpu: 0.0)
        try optIn(f)
        let rows = Self.machines([Self.row(f.me, label: "laptop", cpu: 0.0), Self.row(cpu: 0.6)])
        f.transport.script([.status(200, rows), .status(201, Self.queued)])
        _ = try await f.handlers["dispatch-send"]!([
            "workspace": .string("Acme"), "url": .string("https://github.com/acme/widgets/issues/9"),
        ])
        #expect(try f.body(f.transport.requests.last)["target"] as? String == f.me)
    }

    // MARK: crow dispatch --host auto

    @Test func dispatchSendAutoSendsToTheScorersPick() async throws {
        // This machine isn't opted in to dispatch: it is passed over.
        let f = try fixture(cpu: 0.0)
        f.transport.script([
            .status(200, Self.machines([Self.row(f.me, label: "laptop", cpu: 0.0), Self.row(cpu: 0.6)])),
            .status(201, Self.queued),
        ])
        let out = try await f.handlers["dispatch-send"]!([
            "workspace": .string("Acme"), "url": .string("https://github.com/acme/widgets/issues/3"),
        ])
        #expect(f.paths() == ["/api/crow/machines", "/api/crow/dispatch"])
        #expect(try f.body(f.transport.requests.last)["target"] as? String == Self.miniUID)
        #expect(out["host"]?.objectValue?["label"] == .string("Mini"))
        let pick = try #require(f.picks().last)
        #expect(pick.via == "dispatch")
        #expect(pick.kind == "work")
        #expect(pick.outcome == "queued")
        #expect(pick.candidates.first { $0.thisMachine }?.skip == "dispatch_off")

        // The flag off: `auto` is whichever machine polls first, as before.
        f.setPicker(on: false)
        f.transport.script([.status(201, Self.queued)])
        let before = f.picks().count
        let plain = try await f.handlers["dispatch-send"]!([
            "workspace": .string("Acme"), "url": .string("https://github.com/acme/widgets/issues/4"),
        ])
        #expect(try f.body(f.transport.requests.last)["target"] as? String == "auto")
        #expect(plain["host"] == nil)
        #expect(f.picks().count == before)
    }

    @Test func dispatchSendAutoWithNoFitSendsNothing() async throws {
        let f = try fixture(answers: [.status(200, Self.machines([Self.row(online: false)]))])
        do {
            _ = try await f.handlers["dispatch-send"]!(["workspace": .string("Acme"), "prompt": .string("Hello")])
            Issue.record("no machine should have fit")
        } catch {
            #expect(error.localizedDescription.contains("Mini (offline)"))
            #expect(error.localizedDescription.contains("Nothing was sent"))
        }
        #expect(f.paths() == ["/api/crow/machines"])
        #expect(f.picks().last?.outcome == "no_fit")
    }
}
