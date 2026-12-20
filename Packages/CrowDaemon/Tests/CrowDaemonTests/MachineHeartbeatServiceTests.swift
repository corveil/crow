import CrowCore
import CrowIPC
import CrowPersistence
import Foundation
import Testing
@testable import CrowDaemon

#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

/// crow#1821: the machine heartbeat and `machine-get` / `machine-set-label`,
/// against an in-memory config, a temp `machine.json`, a scripted transport
/// and a clock the test moves. Nothing reaches the network.
@Suite("Machine heartbeat (crow#1821)")
struct MachineHeartbeatServiceTests {
    static let keyA = "sk-citadel-TESTTESTTEST-A"
    static let keyB = "sk-citadel-TESTTESTTEST-B"
    static let t0 = Date(timeIntervalSince1970: 1_797_000_000)

    final class Box<T>: @unchecked Sendable {
        private let lock = NSLock()
        private var _value: T
        init(_ value: T) { _value = value }
        var value: T {
            get { lock.withLock { _value } }
            set { lock.withLock { _value = newValue } }
        }
    }

    /// Records requests and answers each with the next scripted response
    /// (the last one repeats).
    final class Transport: MachineHeartbeatTransport, @unchecked Sendable {
        enum Answer { case status(Int, String), failure(URLError.Code) }
        private let lock = NSLock()
        private var answers: [Answer]
        private var _requests: [URLRequest] = []
        init(_ answers: [Answer]) { self.answers = answers }
        var requests: [URLRequest] { lock.withLock { _requests } }
        func script(_ answers: [Answer]) { lock.withLock { self.answers = answers } }
        func perform(_ request: URLRequest) async throws -> (status: Int, body: Data) {
            let answer: Answer = lock.withLock {
                _requests.append(request)
                return answers.count > 1 ? answers.removeFirst() : answers[0]
            }
            switch answer {
            case .status(let code, let body): return (code, Data(body.utf8))
            case .failure(let code): throw URLError(code)
            }
        }
    }

    static let featureDisabled =
        #"{"error":{"message":"This feature is not enabled for your organization.","type":"feature_disabled"}}"#

    struct Fixture {
        let config: Box<AppConfig>
        let clock: Box<Date>
        let transport: Transport
        let logs: Box<[String]>
        let identity: MachineIdentityStore
        let service: MachineHeartbeatService

        func advance(_ seconds: TimeInterval) { clock.value = clock.value.addingTimeInterval(seconds) }

        func setFlag(on: Bool) {
            var config = self.config.value
            if on {
                try? ExperimentFlags.startTrial(.machinesIdentity, now: clock.value, in: &config)
            } else {
                ExperimentFlags.turnOff(.machinesIdentity, in: &config)
            }
            self.config.value = config
        }

        func bodies() throws -> [[String: Any]] {
            try transport.requests.map { request in
                let data = try #require(request.httpBody)
                return try #require(try JSONSerialization.jsonObject(with: data) as? [String: Any])
            }
        }
    }

    static func gateway(_ base: String, key: String) -> WorkspaceGateway {
        WorkspaceGateway(baseURL: base, customHeaders: ["x-citadel-api-key": "Bearer \(key)"])
    }

    /// Four workspaces: two opted in on one gateway (one destination), one
    /// opted in on another org's key at the same base URL (a second
    /// destination), and one on a gateway that doesn't upload.
    static func workspaces() -> [WorkspaceInfo] {
        [
            WorkspaceInfo(name: "RadiusMethod", uploadSessionLogs: true,
                          gateway: gateway("https://corveil.example/", key: keyA)),
            WorkspaceInfo(name: "Corveil", uploadSessionLogs: true,
                          gateway: gateway("https://corveil.example", key: keyA)),
            WorkspaceInfo(name: "Acme", uploadSessionLogs: true,
                          gateway: gateway("https://corveil.example", key: keyB)),
            WorkspaceInfo(name: "Private", uploadSessionLogs: false,
                          gateway: gateway("https://other.example", key: keyA)),
        ]
    }

    func fixture(flagOn: Bool = true, answers: [Transport.Answer] = [.status(200, "{}")]) throws -> Fixture {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("machine-hb-\(UUID().uuidString)")
            .appendingPathComponent("machine.json")
        let identity = MachineIdentityStore(url: url, platformUUID: { "TEST-PLATFORM-UUID" }, log: { _ in })
        var config = AppConfig()
        config.workspaces = Self.workspaces()
        let box = Box(config)
        let clock = Box(Self.t0)
        let transport = Transport(answers)
        let logs = Box<[String]>([])
        let service = MachineHeartbeatService(
            devRoot: "/nonexistent", identity: identity, transport: transport,
            loadConfig: { _ in box.value }, resolveSecret: { _ in nil }, now: { clock.value },
            hostFacts: { MachineHostFacts(defaultLabel: "studio", os: "macOS 26.2.0", arch: "arm64", alwaysOn: true) },
            agentKinds: { ["codex", "claude-code"] }, crowVersion: { "1.2.3+abc1234" },
            log: { line in logs.value.append(line) })
        let f = Fixture(config: box, clock: clock, transport: transport, logs: logs, identity: identity, service: service)
        if flagOn { f.setFlag(on: true) }
        return f
    }

    // MARK: Flag off

    @Test func flagOffSendsNothing() async throws {
        let f = try fixture(flagOn: false)
        for _ in 0..<3 {
            #expect(await f.service.tick() == MachineHeartbeat.interval)
            f.advance(30)
        }
        #expect(f.transport.requests.isEmpty)
        #expect(await f.service.statuses().isEmpty)
        #expect(await !f.service.isEnabled)
    }

    @Test func turningTheFlagOffStopsHeartbeatsAndForgetsDestinations() async throws {
        let f = try fixture()
        await f.service.tick()
        #expect(f.transport.requests.count == 2)
        f.setFlag(on: false)
        f.advance(30)
        await f.service.tick()
        f.advance(30)
        await f.service.tick()
        #expect(f.transport.requests.count == 2)
        #expect(await f.service.statuses().isEmpty)
    }

    // MARK: Flag on

    @Test func flagOnSendsOneHeartbeatPerDistinctDestination() async throws {
        let f = try fixture()
        await f.service.tick()
        let requests = f.transport.requests
        #expect(requests.count == 2)
        let id = f.identity.current().machineID
        #expect(requests.allSatisfy { $0.url?.absoluteString == "https://corveil.example/api/crow/machines/\(id)" })
        #expect(requests.allSatisfy { $0.httpMethod == "PUT" })
        #expect(Set(requests.compactMap { $0.value(forHTTPHeaderField: "Authorization") })
            == ["Bearer \(Self.keyA)", "Bearer \(Self.keyB)"])

        // Each destination names its own opted-in workspaces; the one that
        // doesn't upload is never sent.
        var byKey: [String: [String: Any]] = [:]
        for (request, body) in zip(requests, try f.bodies()) {
            byKey[request.value(forHTTPHeaderField: "Authorization") ?? ""] = body
        }
        let a = try #require(byKey["Bearer \(Self.keyA)"])
        let b = try #require(byKey["Bearer \(Self.keyB)"])
        #expect((a["capabilities"] as? [String: Any])?["workspaces"] as? [String] == ["Corveil", "RadiusMethod"])
        #expect((b["capabilities"] as? [String: Any])?["workspaces"] as? [String] == ["Acme"])
        #expect((a["capabilities"] as? [String: Any])?["agent_kinds"] as? [String] == ["claude-code", "codex"])
        #expect(a["label"] as? String == "studio")
        #expect(a["os"] as? String == "macOS 26.2.0")
        #expect(a["arch"] as? String == "arm64")
        #expect(a["crow_version"] as? String == "1.2.3+abc1234")
        #expect(a["always_on"] as? Bool == true)

        let statuses = await f.service.statuses()
        #expect(statuses.count == 2)
        #expect(statuses.allSatisfy { $0.lastOKAt == Self.t0 && $0.lastError == nil && $0.paused == nil })
        #expect(statuses.allSatisfy { $0.nextAttemptAt == Self.t0.addingTimeInterval(30) })
    }

    @Test func healthyDestinationsBeatEveryThirtySeconds() async throws {
        let f = try fixture()
        await f.service.tick()
        f.advance(10)
        // Not due yet: the loop is told to sleep the 20 s that are left.
        #expect(await f.service.tick() == 20)
        #expect(f.transport.requests.count == 2)
        f.advance(20)
        await f.service.tick()
        #expect(f.transport.requests.count == 4)
    }

    @Test func theLabelFollowsTheStoredLabel() async throws {
        let f = try fixture()
        try f.identity.setLabel("Mac mini (reviews)")
        await f.service.tick()
        #expect(try f.bodies().allSatisfy { $0["label"] as? String == "Mac mini (reviews)" })
    }

    // MARK: Failures

    @Test func failuresBackOffAndRecover() async throws {
        let f = try fixture(answers: [.status(503, "")])
        await f.service.tick()
        var statuses = await f.service.statuses()
        #expect(statuses.allSatisfy { $0.consecutiveFailures == 1 && $0.lastError == "HTTP 503" })
        #expect(statuses.allSatisfy { $0.nextAttemptAt == Self.t0.addingTimeInterval(60) })

        // Nothing is sent before the backoff ends.
        f.advance(30)
        await f.service.tick()
        #expect(f.transport.requests.count == 2)

        f.advance(30)
        await f.service.tick()
        #expect(f.transport.requests.count == 4)
        statuses = await f.service.statuses()
        #expect(statuses.allSatisfy { $0.consecutiveFailures == 2 })
        #expect(statuses.allSatisfy { $0.nextAttemptAt == Self.t0.addingTimeInterval(60 + 120) })

        f.transport.script([.status(200, "{}")])
        f.advance(120)
        await f.service.tick()
        statuses = await f.service.statuses()
        #expect(statuses.allSatisfy { $0.consecutiveFailures == 0 && $0.lastError == nil && $0.lastOKAt != nil })
    }

    @Test func aTransportErrorIsATransientFailure() async throws {
        let f = try fixture(answers: [.failure(.timedOut)])
        await f.service.tick()
        let statuses = await f.service.statuses()
        #expect(statuses.allSatisfy { $0.lastError == "network error: timed out" && $0.consecutiveFailures == 1 })
    }

    @Test func featureDisabledPausesTheDestinationUntilConfigChanges() async throws {
        let f = try fixture(answers: [.status(404, Self.featureDisabled)])
        await f.service.tick()
        #expect(f.transport.requests.count == 2)
        let statuses = await f.service.statuses()
        #expect(statuses.allSatisfy { $0.paused == "feature_disabled" && $0.nextAttemptAt == nil })
        let pauseLines = f.logs.value.filter { $0.contains("paused") }
        #expect(pauseLines.count == 2)

        // Paused: nothing more is sent, and nothing more is logged.
        for _ in 0..<5 {
            f.advance(900)
            await f.service.tick()
        }
        #expect(f.transport.requests.count == 2)
        #expect(f.logs.value.filter { $0.contains("paused") }.count == 2)

        // A config change lifts the pause.
        f.transport.script([.status(200, "{}")])
        var config = f.config.value
        config.workspaces[0].name = "RadiusMethod2"
        f.config.value = config
        await f.service.tick()
        #expect(f.transport.requests.count == 4)
        #expect(await f.service.statuses().allSatisfy { $0.paused == nil && $0.lastError == nil })
    }

    @Test func restartingTheTrialLiftsAPause() async throws {
        let f = try fixture(answers: [.status(404, Self.featureDisabled)])
        await f.service.tick()
        f.transport.script([.status(201, "{}")])
        f.advance(60)
        f.setFlag(on: true) // a new trial: a new startedAt
        await f.service.tick()
        #expect(f.transport.requests.count == 4)
        #expect(await f.service.statuses().allSatisfy { $0.paused == nil })
    }

    @Test func aConflictPausesToo() async throws {
        let f = try fixture(answers: [.status(409, #"{"error":{"message":"taken","type":"conflict"}}"#)])
        await f.service.tick()
        #expect(await f.service.statuses().allSatisfy { $0.paused == "conflict" })
        f.advance(3600)
        await f.service.tick()
        #expect(f.transport.requests.count == 2)
    }

    // MARK: Secrets

    @Test func noGatewayKeyAppearsInAnyLogLineOrStatus() async throws {
        let f = try fixture(answers: [
            .status(200, "{}"), .status(200, "{}"),
            // A server that echoes the key back must not get it into a log.
            .status(400, #"{"error":{"message":"bad key \#(Self.keyA) and \#(Self.keyB)","type":"invalid_request"}}"#),
            .status(400, #"{"error":{"message":"bad key \#(Self.keyA) and \#(Self.keyB)","type":"invalid_request"}}"#),
            .failure(.cannotConnectToHost), .failure(.cannotConnectToHost),
            .status(200, "{}"), .status(200, "{}"),
            .status(404, Self.featureDisabled),
        ])
        for _ in 0..<6 {
            await f.service.tick()
            f.advance(900)
        }
        #expect(!f.logs.value.isEmpty)
        for line in f.logs.value {
            #expect(!line.contains(Self.keyA), "\(line)")
            #expect(!line.contains(Self.keyB), "\(line)")
        }
        for status in await f.service.statuses() {
            #expect(!(status.lastError ?? "").contains("TESTTESTTEST"))
        }
        // The flag-on, registered, failed, recovered and paused lines all ran.
        let all = f.logs.value.joined(separator: "\n")
        #expect(all.contains("registered"))
        #expect(all.contains("failed"))
        #expect(all.contains("ok after"))
        #expect(all.contains("paused"))
    }

    // MARK: Destinations

    @Test func aWorkspaceWithAnUnresolvableKeyIsRetriedLater() async throws {
        let calls = Box(0)
        var config = AppConfig()
        config.workspaces = [WorkspaceInfo(
            name: "Vaulted", uploadSessionLogs: true,
            gateway: WorkspaceGateway(baseURL: "https://corveil.example",
                                      customHeaders: ["x-citadel-api-key": "op://vault/corveil/key"]))]
        try ExperimentFlags.startTrial(.machinesIdentity, now: Self.t0, in: &config)
        let frozen = config
        let clock = Box(Self.t0)
        let transport = Transport([.status(200, "{}")])
        let resolved = Box(false)
        let service = MachineHeartbeatService(
            devRoot: "/nonexistent",
            identity: MachineIdentityStore(
                url: FileManager.default.temporaryDirectory.appendingPathComponent("machine-\(UUID().uuidString).json"),
                platformUUID: { nil }, log: { _ in }),
            transport: transport, loadConfig: { _ in frozen },
            resolveSecret: { _ in calls.value += 1; return resolved.value ? "sk-from-vault" : nil },
            now: { clock.value }, hostFacts: { MachineHostFacts(defaultLabel: "h", os: "o", arch: "a", alwaysOn: false) },
            agentKinds: { [] }, crowVersion: { "v" }, log: { _ in })

        await service.tick()
        #expect(transport.requests.isEmpty)
        #expect(calls.value == 1)
        // Not re-read every tick.
        clock.value = Self.t0.addingTimeInterval(60)
        await service.tick()
        #expect(calls.value == 1)
        // Re-read after the retry window, and sent once it resolves.
        resolved.value = true
        clock.value = Self.t0.addingTimeInterval(MachineHeartbeatService.unresolvedRetry)
        await service.tick()
        #expect(calls.value == 2)
        #expect(transport.requests.first?.value(forHTTPHeaderField: "Authorization") == "Bearer sk-from-vault")
    }

    // MARK: RPCs

    @Test func machineGetReportsTheIdLabelAndDestinationsOnlyWhileOn() async throws {
        let f = try fixture()
        await f.service.tick()
        let config = f.config
        let handlers = makeMachineHandlers(
            identity: f.identity, heartbeat: f.service, devRoot: "/nonexistent",
            defaultLabel: { "studio" }, loadConfig: { _ in config.value })
        var out = try await handlers["machine-get"]!([:])
        #expect(out["machine_id"] == .string(f.identity.current().machineID))
        #expect(out["label"] == .string("studio"))
        #expect(out["label_source"] == .string("host_name"))
        #expect(out["flag"]?.objectValue?["on"] == .bool(true))
        let destinations = out["destinations"]?.arrayValue ?? []
        #expect(destinations.count == 2)
        let first = try #require(destinations.first?.objectValue)
        #expect(first["base_url"] == .string("https://corveil.example"))
        #expect(first["last_ok_at"] == .string("2026-12-11T14:40:00Z"))
        #expect(first["last_error"] == .null)
        #expect(first["paused"] == .null)
        // The JSON never carries a key.
        #expect(!"\(out)".contains("TESTTESTTEST"))

        f.setFlag(on: false)
        out = try await handlers["machine-get"]!([:])
        #expect(out["flag"]?.objectValue?["on"] == .bool(false))
        #expect(out["destinations"] == .array([]))
    }

    @Test func machineSetLabelSetsClearsAndRefuses() async throws {
        let f = try fixture(flagOn: false)
        let config = f.config
        let handlers = makeMachineHandlers(
            identity: f.identity, heartbeat: nil, devRoot: "/nonexistent",
            defaultLabel: { "studio" }, loadConfig: { _ in config.value })
        var out = try await handlers["machine-set-label"]!(["label": .string("  Mac mini  ")])
        #expect(out["label"] == .string("Mac mini"))
        #expect(out["label_source"] == .string("custom"))
        #expect(f.identity.current().label == "Mac mini")

        out = try await handlers["machine-set-label"]!(["label": .null])
        #expect(out["label"] == .string("studio"))
        #expect(out["label_source"] == .string("host_name"))

        await #expect(throws: (any Error).self) {
            _ = try await handlers["machine-set-label"]!(["label": .string("a\nb")])
        }
        await #expect(throws: (any Error).self) {
            _ = try await handlers["machine-set-label"]!([:])
        }
        await #expect(throws: (any Error).self) {
            _ = try await handlers["machine-set-label"]!(["label": .int(3)])
        }
    }

    // MARK: Uploads

    @Test func uploadsCarryTheMachineIDOnlyWhileTheFlagIsOn() throws {
        let collector = LogSyncCollector(devRoot: "/nonexistent", machineID: { "MACHINE-ID" })
        var config = AppConfig()
        #expect(collector.uploadMachineID(config) == nil)
        try ExperimentFlags.startTrial(.machinesIdentity, now: Date(), in: &config)
        #expect(collector.uploadMachineID(config) == "MACHINE-ID")
        ExperimentFlags.turnOff(.machinesIdentity, in: &config)
        #expect(collector.uploadMachineID(config) == nil)
    }

    @Test func backfillCarriesTheMachineIDOnlyWhileTheFlagIsOn() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("machine-backfill-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir.appendingPathComponent(".claude"), withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        var config = AppConfig()
        try ConfigStore.saveConfig(config, devRoot: dir.path)
        let service = BackfillService(devRoot: dir.path)
        #expect(service.machineID() == nil)
        try ExperimentFlags.startTrial(.machinesIdentity, now: Date(), in: &config)
        try ConfigStore.saveConfig(config, devRoot: dir.path)
        #expect(service.machineID() == MachineIdentityStore.shared.current().machineID)
    }
}
