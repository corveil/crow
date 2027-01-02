import CrowCore
import CrowIPC
import CrowPersistence
import Foundation
import Testing
@testable import CrowDaemon

#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

/// crow#1825: the live-state push, against an in-memory config, scripted
/// session rows, a scripted transport and a clock the test moves. Nothing
/// reaches the network.
@Suite("Fleet push (crow#1825)")
struct FleetPushServiceTests {
    typealias Box = MachineHeartbeatServiceTests.Box
    typealias Transport = MachineHeartbeatServiceTests.Transport

    static let keyA = MachineHeartbeatServiceTests.keyA
    static let keyB = MachineHeartbeatServiceTests.keyB
    static let t0 = MachineHeartbeatServiceTests.t0
    static let devRoot = "/devroot"

    static let radiusWork = "11111111-0000-0000-0000-000000000001"
    static let acmeWork = "11111111-0000-0000-0000-000000000002"
    static let privateWork = "11111111-0000-0000-0000-000000000003"
    static let review = "11111111-0000-0000-0000-000000000004"
    static let taggedManager = "11111111-0000-0000-0000-000000000005"
    static let primaryManager = "00000000-0000-0000-0000-000000000000"
    static let corveilWork = "11111111-0000-0000-0000-000000000007"

    struct Fixture {
        let config: Box<AppConfig>
        let unreadable: Box<Bool>
        let clock: Box<Date>
        let transport: Transport
        let logs: Box<[String]>
        let rows: Box<[[String: JSONValue]]>
        let failSessions: Box<Bool>
        let identity: MachineIdentityStore
        let service: FleetPushService

        func advance(_ seconds: TimeInterval) { clock.value = clock.value.addingTimeInterval(seconds) }

        func set(_ spec: ExperimentSpec, on: Bool) {
            var config = self.config.value
            if on {
                try? ExperimentFlags.startTrial(spec, now: clock.value, in: &config)
            } else {
                ExperimentFlags.turnOff(spec, in: &config)
            }
            self.config.value = config
        }

        /// Change one row's activity, as a hook or the runtime would.
        func setActivity(_ id: String, _ activity: String) {
            rows.value = rows.value.map { row in
                guard row["id"]?.stringValue == id else { return row }
                var row = row
                row["activity"] = .string(activity)
                return row
            }
        }

        func body(_ request: URLRequest) throws -> [String: Any] {
            let data = try #require(request.httpBody)
            return try #require(try JSONSerialization.jsonObject(with: data) as? [String: Any])
        }

        func sessionIDs(_ request: URLRequest) throws -> [String] {
            let sessions = try #require(try body(request)["sessions"] as? [[String: Any]])
            return sessions.compactMap { $0["session_uid"] as? String }.sorted()
        }
    }

    static func row(_ id: String, kind: String = "work", worktree: String? = nil, extra: [String: JSONValue] = [:]) -> [String: JSONValue] {
        var row: [String: JSONValue] = [
            "id": .string(id), "name": .string("session-\(id.suffix(1))"), "kind": .string(kind),
            "status": .string("active"), "agent_kind": .string("claude-code"), "activity": .string("working"),
        ]
        if let worktree { row["worktree_path"] = .string(worktree) }
        return row.merging(extra) { _, new in new }
    }

    /// One session per case the opt-in has to get right.
    static func rows(config: AppConfig) -> [[String: JSONValue]] {
        let radius = config.workspaces.first { $0.name == "RadiusMethod" }!.id
        return [
            row(radiusWork, worktree: "\(devRoot)/RadiusMethod/crow-1-fix"),
            row(acmeWork, worktree: "\(devRoot)/Acme/api-2-fix"),
            // Its workspace doesn't upload session logs.
            row(privateWork, worktree: "\(devRoot)/Private/p-3-fix"),
            // Under no configured workspace.
            row(review, kind: "review", worktree: "\(devRoot)/crow-reviews/crow-pr-4"),
            row(taggedManager, kind: "manager", extra: ["manager_workspace_id": .string(radius.uuidString)]),
            row(primaryManager, kind: "manager"),
            // The folder differs in case from the configured name.
            row(corveilWork, worktree: "\(devRoot)/corveil/corveil-7-fix"),
        ]
    }

    func fixture(
        fleet: Bool = true, identityFlag: Bool = true, answers: [Transport.Answer] = [.status(200, #"{"accepted":1}"#)]
    ) async throws -> Fixture {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("fleet-push-\(UUID().uuidString)")
            .appendingPathComponent("machine.json")
        let identity = MachineIdentityStore(url: url, platformUUID: { "TEST-PLATFORM-UUID" }, log: { _ in })
        var config = AppConfig()
        config.workspaces = MachineHeartbeatServiceTests.workspaces()
        let box = Box(config)
        let unreadable = Box(false)
        let clock = Box(Self.t0)
        let transport = Transport(answers)
        let logs = Box<[String]>([])
        let rows = Box(Self.rows(config: config))
        let failSessions = Box(false)
        let service = FleetPushService(
            devRoot: Self.devRoot, identity: identity, transport: transport,
            loadConfig: { _ in unreadable.value ? nil : box.value }, resolveSecret: { _ in nil },
            now: { clock.value }, homeDirectory: "/Users/tester", log: { line in logs.value.append(line) })
        await service.attach { method, _ in
            switch method {
            case "list-sessions":
                if failSessions.value { throw FleetPushService.ReadError(message: "list-sessions failed") }
                return ["sessions": .array(rows.value.map(JSONValue.object))]
            case "list-sessions-live": return ["sessions": .object([:])]
            case "page-list": return ["pages": .array([])]
            case "list-reviews": return ["reviews": .array([]), "loaded": .bool(true)]
            default: return [:]
            }
        }
        let f = Fixture(
            config: box, unreadable: unreadable, clock: clock, transport: transport, logs: logs, rows: rows,
            failSessions: failSessions, identity: identity, service: service)
        if identityFlag { f.set(.machinesIdentity, on: true) }
        if fleet { f.set(.machinesFleet, on: true) }
        return f
    }

    // MARK: - The flags

    @Test("Off, or on without machines.identity, nothing is sent")
    func flagsGateThePush() async throws {
        let off = try await fixture(fleet: false)
        await off.service.tick()
        #expect(off.transport.requests.isEmpty)
        #expect(await off.service.isEnabled == false)

        let noIdentity = try await fixture(identityFlag: false)
        await noIdentity.service.tick()
        #expect(noIdentity.transport.requests.isEmpty)

        // Turned off after sending: the next pass sends nothing.
        let f = try await fixture()
        await f.service.tick()
        #expect(f.transport.requests.count == 2)
        f.set(.machinesFleet, on: false)
        f.advance(FleetPush.keepAlive + 1)
        await f.service.noteChange()
        await f.service.tick()
        #expect(f.transport.requests.count == 2)
        #expect(f.logs.value.contains { $0.contains("no live state is sent") })
    }

    // MARK: - What goes where

    @Test("Each destination gets only its own opted-in workspaces' sessions")
    func mixedWorkspaces() async throws {
        let f = try await fixture()
        await f.service.tick()
        let machineID = f.identity.current().machineID
        let a = try #require(f.transport.requests(key: Self.keyA).first)
        let b = try #require(f.transport.requests(key: Self.keyB).first)
        #expect(a.httpMethod == "PUT")
        #expect(a.url?.absoluteString == "https://corveil.example/api/crow/machines/\(machineID)/sessions")
        // RadiusMethod and Corveil share key A; the tagged Manager rides with
        // RadiusMethod. Acme alone is key B.
        #expect(try f.sessionIDs(a) == [Self.radiusWork, Self.taggedManager, Self.corveilWork].sorted())
        #expect(try f.sessionIDs(b) == [Self.acmeWork])
        let workspaces = try #require(try f.body(a)["sessions"] as? [[String: Any]]).compactMap { $0["workspace"] as? String }
        #expect(Set(workspaces) == ["RadiusMethod", "Corveil"])
        // The non-uploading workspace, the review folder and the primary
        // Manager appear in no request at all.
        for request in f.transport.requests {
            let text = String(decoding: request.httpBody ?? Data(), as: UTF8.self)
            for id in [Self.privateWork, Self.review, Self.primaryManager] {
                #expect(!text.contains(id))
            }
            #expect(!text.contains("Private"))
            #expect(!text.contains(Self.keyA) && !text.contains(Self.keyB))
        }
    }

    @Test("A pass that can't read the sessions sends nothing, rather than an empty snapshot")
    func readFailureSendsNothing() async throws {
        let f = try await fixture()
        f.failSessions.value = true
        await f.service.tick()
        #expect(f.transport.requests.isEmpty)
        #expect(f.logs.value.contains { $0.contains("could not read the sessions") })
    }

    // MARK: - When

    @Test("Changes are debounced to one push per 15 s per destination")
    func debounce() async throws {
        let f = try await fixture()
        await f.service.tick()
        #expect(f.transport.requests(key: Self.keyA).count == 1)

        // A change 5 s later waits for the window's end.
        f.advance(5)
        f.setActivity(Self.radiusWork, "waiting")
        await f.service.noteChange()
        let wait = await f.service.tick()
        #expect(f.transport.requests(key: Self.keyA).count == 1)
        #expect(wait == 10)

        // A second change inside the window rides with the first.
        f.advance(5)
        f.setActivity(Self.taggedManager, "idle")
        await f.service.noteChange()
        await f.service.tick()
        #expect(f.transport.requests(key: Self.keyA).count == 1)

        f.advance(5)
        await f.service.tick()
        let a = f.transport.requests(key: Self.keyA)
        #expect(a.count == 2)
        let sessions = try #require(try f.body(a[1])["sessions"] as? [[String: Any]])
        let activity = Dictionary(uniqueKeysWithValues: sessions.map { ($0["session_uid"] as! String, $0["activity"] as! String) })
        #expect(activity[Self.radiusWork] == "waiting_input")
        #expect(activity[Self.taggedManager] == "idle")
        // Key B's workspaces didn't change: its body is the same, so it isn't sent again.
        #expect(f.transport.requests(key: Self.keyB).count == 1)
    }

    @Test("A change that leaves the body the same sends nothing")
    func unchangedBodyIsNotResent() async throws {
        let f = try await fixture()
        await f.service.tick()
        f.advance(20)
        await f.service.noteChange()
        await f.service.tick()
        #expect(f.transport.requests.count == 2)
    }

    @Test("With nothing changed, the snapshot goes out again every 5 minutes")
    func keepAlive() async throws {
        let f = try await fixture()
        await f.service.tick()
        f.advance(FleetPush.keepAlive - 1)
        let wait = await f.service.tick()
        #expect(f.transport.requests.count == 2)
        #expect(wait == 1)
        f.advance(1)
        await f.service.tick()
        #expect(f.transport.requests.count == 4)
        let first = f.transport.requests(key: Self.keyA)
        #expect(first[0].httpBody == first[1].httpBody)
    }

    // MARK: - Failures

    @Test("A failure backs off, then recovers")
    func backoff() async throws {
        let f = try await fixture(answers: [.status(503, "{}")])
        await f.service.tick()
        let a = try #require(await f.service.statuses().first { $0.workspaces.contains("RadiusMethod") })
        #expect(a.consecutiveFailures == 1)
        #expect(a.nextAttemptAt == Self.t0.addingTimeInterval(60))
        // A change before the backoff ends doesn't send.
        f.advance(20)
        f.setActivity(Self.radiusWork, "idle")
        await f.service.noteChange()
        await f.service.tick()
        #expect(f.transport.requests(key: Self.keyA).count == 1)

        f.transport.script([.status(200, "{}")])
        f.advance(40)
        await f.service.tick()
        #expect(f.transport.requests(key: Self.keyA).count == 2)
        let ok = try #require(await f.service.statuses().first { $0.workspaces.contains("RadiusMethod") })
        #expect(ok.consecutiveFailures == 0)
        #expect(ok.lastOKAt == f.clock.value)
        #expect(ok.sessionsSent == 3)
        #expect(f.logs.value.contains { $0.contains("ok after 1 failure(s)") })
    }

    @Test("feature_disabled pauses the destination, logged once, until the hourly check")
    func featureDisabledPauses() async throws {
        let f = try await fixture(answers: [.status(404, MachineHeartbeatServiceTests.featureDisabled)])
        await f.service.tick()
        let paused = try #require(await f.service.statuses().first)
        #expect(paused.paused == "feature_disabled")
        f.advance(FleetPush.keepAlive + 1)
        f.setActivity(Self.radiusWork, "idle")
        await f.service.noteChange()
        await f.service.tick()
        #expect(f.transport.requests.count == 2)
        f.advance(MachineHeartbeat.pausedRetry)
        await f.service.tick()
        #expect(f.transport.requests.count == 4)
        #expect(f.logs.value.filter { $0.contains("paused") }.count == 2)  // once per destination
    }

    @Test("No key reaches a log line")
    func noKeyInLogs() async throws {
        let f = try await fixture(answers: [.status(400, #"{"error":{"message":"bad key \#(Self.keyA)"}}"#)])
        await f.service.tick()
        #expect(!f.logs.value.isEmpty)
        for line in f.logs.value {
            #expect(!line.contains(Self.keyA) && !line.contains(Self.keyB))
        }
    }

    @Test("A machine key is neither the credential nor in the snapshot (ADR 0057)",
          arguments: ["crv_machine_" + String(repeating: "0f", count: 24), "odd-hand-edited-value"])
    func noMachineKeyInTheSnapshot(_ machineKey: String) async throws {
        let f = try await fixture()
        for i in f.config.value.workspaces.indices { f.config.value.workspaces[i].gateway?.machineKey = machineKey }
        f.rows.value = f.rows.value.map { $0.merging(["name": .string("use \(machineKey) now")]) { _, new in new } }
        await f.service.tick()
        #expect(!f.transport.requests.isEmpty)
        for request in f.transport.requests {
            #expect(["Bearer \(Self.keyA)", "Bearer \(Self.keyB)"]
                .contains(request.value(forHTTPHeaderField: "Authorization") ?? ""))
            let body = String(decoding: try #require(request.httpBody), as: UTF8.self)
            #expect(!body.contains(machineKey) && body.contains("use "))
        }
    }

    // MARK: - Preview

    @Test("The preview is exactly the body the next push sends, and sends nothing")
    func previewMatchesThePush() async throws {
        let f = try await fixture()
        let preview = try await f.service.preview(baseURL: nil, workspace: "radiusmethod")
        #expect(f.transport.requests.isEmpty)
        #expect(preview.flagOn)
        #expect(preview.workspaces == ["Corveil", "RadiusMethod"])
        await f.service.tick()
        let sent = try #require(f.transport.requests(key: Self.keyA).first)
        #expect(sent.httpBody == preview.fitted.data)
    }

    @Test("The preview needs one destination: by base URL, by workspace, or the only one")
    func previewPicksOneDestination() async throws {
        let f = try await fixture(fleet: false)
        await #expect(throws: FleetPushService.PreviewError.self) {
            _ = try await f.service.preview(baseURL: "https://corveil.example/", workspace: nil)
        }
        await #expect(throws: FleetPushService.PreviewError.self) {
            _ = try await f.service.preview(baseURL: "https://nowhere.example", workspace: nil)
        }
        // With the flag off it still builds, and says so.
        let acme = try await f.service.preview(baseURL: "https://CORVEIL.example/", workspace: "Acme")
        #expect(!acme.flagOn)
        #expect(acme.fitted.sessionCount == 1)

        // One destination left: no filter needed.
        var config = f.config.value
        config.workspaces = config.workspaces.filter { $0.name == "Acme" }
        f.config.value = config
        let only = try await f.service.preview(baseURL: nil, workspace: nil)
        #expect(only.workspaces == ["Acme"])
        #expect(f.transport.requests.isEmpty)
    }

    @Test("Preview over RPC prints the body; machine-get reports the fleet destinations")
    func rpcSurfaces() async throws {
        let f = try await fixture()
        let handlers = makeMachineHandlers(
            identity: f.identity, heartbeat: nil, fleet: f.service, devRoot: Self.devRoot,
            defaultLabel: { "studio" }, loadConfig: { _ in f.config.value })
        let preview = try await handlers["machine-fleet-preview"]!(["workspace": .string("Acme")])
        #expect(preview["flag"]?.objectValue?["key"] == .string("machines.fleet"))
        #expect(preview["session_count"] == .int(1))
        let sessions = preview["body"]?.objectValue?["sessions"]?.arrayValue ?? []
        #expect(sessions.compactMap { $0.objectValue?["session_uid"]?.stringValue } == [Self.acmeWork])

        await f.service.tick()
        let status = try await handlers["machine-get"]!([:])
        let fleet = try #require(status["fleet"]?.objectValue)
        #expect(fleet["flag"]?.objectValue?["on"] == .bool(true))
        #expect(fleet["debounce_seconds"] == .int(15))
        #expect(fleet["keep_alive_seconds"] == .int(300))
        let destinations = fleet["destinations"]?.arrayValue ?? []
        #expect(destinations.count == 2)
        #expect(destinations.allSatisfy { $0.objectValue?["last_ok_at"] != .null })

        await #expect(throws: (any Error).self) {
            _ = try await handlers["machine-fleet-preview"]!(["destination": .int(3)])
        }
    }
}
