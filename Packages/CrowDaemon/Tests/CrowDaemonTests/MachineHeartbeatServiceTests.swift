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
    /// (the last one repeats), or with a fixed answer for one key.
    final class Transport: MachineHeartbeatTransport, @unchecked Sendable {
        enum Answer { case status(Int, String), failure(URLError.Code) }
        private let lock = NSLock()
        private var answers: [Answer]
        private var byKey: [String: Answer] = [:]
        private var byPath: [String: Answer] = [:]
        private var _requests: [URLRequest] = []
        init(_ answers: [Answer]) { self.answers = answers }
        var requests: [URLRequest] { lock.withLock { _requests } }
        func script(_ answers: [Answer]) { lock.withLock { self.answers = answers } }
        /// Answer every request sent with `key` this way, whatever the script says.
        func answer(key: String, with answer: Answer) { lock.withLock { byKey["Bearer \(key)"] = answer } }
        /// Answer every request for `path` this way: for requests sent at once.
        func answer(path: String, with answer: Answer) { lock.withLock { byPath[path] = answer } }
        func requests(key: String) -> [URLRequest] {
            requests.filter { $0.value(forHTTPHeaderField: "Authorization") == "Bearer \(key)" }
        }
        func perform(_ request: URLRequest) async throws -> (status: Int, body: Data) {
            let answer: Answer = lock.withLock {
                _requests.append(request)
                if let path = request.url?.path, let fixed = byPath[path] { return fixed }
                if let auth = request.value(forHTTPHeaderField: "Authorization"), let fixed = byKey[auth] {
                    return fixed
                }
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
        /// While true, `loadConfig` answers nil, as for a config caught mid-write.
        let unreadable: Box<Bool>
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
        let unreadable = Box(false)
        let clock = Box(Self.t0)
        let transport = Transport(answers)
        let logs = Box<[String]>([])
        let service = MachineHeartbeatService(
            devRoot: "/nonexistent", identity: identity, transport: transport,
            loadConfig: { _ in unreadable.value ? nil : box.value }, resolveSecret: { _ in nil }, now: { clock.value },
            hostFacts: { MachineHostFacts(defaultLabel: "studio", os: "macOS 26.2.0", arch: "arm64", alwaysOn: true) },
            agentKinds: { ["codex", "claude-code"] }, crowVersion: { "1.2.3+abc1234" },
            log: { line in logs.value.append(line) })
        let f = Fixture(
            config: box, unreadable: unreadable, clock: clock, transport: transport, logs: logs,
            identity: identity, service: service)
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
        let check = Self.t0.addingTimeInterval(MachineHeartbeat.pausedRetry)
        #expect(statuses.allSatisfy { $0.paused == "feature_disabled" && $0.nextAttemptAt == check })
        let pauseLines = f.logs.value.filter { $0.contains("paused") }
        #expect(pauseLines.count == 2)
        #expect(pauseLines.allSatisfy { $0.contains("checked again hourly") })

        // Paused: nothing more is sent within the hour, and nothing more is logged.
        for _ in 0..<3 {
            f.advance(900)
            await f.service.tick()
        }
        #expect(f.transport.requests.count == 2)
        #expect(f.logs.value.filter { $0.contains("paused") }.count == 2)

        // A change to a destination's own workspace lifts its pause. The
        // other org's destination, untouched, stays paused.
        f.transport.script([.status(200, "{}")])
        var config = f.config.value
        config.workspaces[0].name = "RadiusMethod2"
        f.config.value = config
        await f.service.tick()
        #expect(f.transport.requests.count == 3)
        #expect(f.transport.requests(key: Self.keyA).count == 2)
        let after = await f.service.statuses()
        let a = try #require(after.first { $0.workspaces == ["Corveil", "RadiusMethod2"] })
        let b = try #require(after.first { $0.workspaces == ["Acme"] })
        #expect(a.paused == nil && a.lastError == nil)
        #expect(b.paused == "feature_disabled")
    }

    @Test func aPauseIsPerDestinationAndOnlyItsOwnConfigLiftsIt() async throws {
        // Org A's key draws a 409; org B's is healthy.
        let f = try fixture()
        f.transport.answer(key: Self.keyA, with: .status(409, #"{"error":{"message":"taken","type":"conflict"}}"#))
        await f.service.tick()
        func status(_ workspaces: [String]) async throws -> MachineHeartbeatService.DestinationStatus {
            try #require(await f.service.statuses().first { $0.workspaces == workspaces })
        }
        #expect(try await status(["Corveil", "RadiusMethod"]).paused == "conflict")
        #expect(try await status(["Acme"]).paused == nil)
        #expect(try await status(["Acme"]).lastOKAt == Self.t0)

        // B keeps its 30 s beat while A stays paused.
        f.advance(MachineHeartbeat.interval)
        await f.service.tick()
        #expect(f.transport.requests(key: Self.keyA).count == 1)
        #expect(f.transport.requests(key: Self.keyB).count == 2)

        // Editing B's workspace sends B again at once, and doesn't lift A's pause.
        var config = f.config.value
        config.workspaces[2].name = "Acme2"
        f.config.value = config
        f.advance(1)
        await f.service.tick()
        #expect(f.transport.requests(key: Self.keyB).count == 3)
        #expect(f.transport.requests(key: Self.keyA).count == 1)
        #expect(try await status(["Corveil", "RadiusMethod"]).paused == "conflict")

        // Editing one of A's workspaces does: A is sent again at once.
        config.workspaces[1].name = "Corveil2"
        f.config.value = config
        f.advance(1)
        await f.service.tick()
        #expect(f.transport.requests(key: Self.keyA).count == 2)
        #expect(try await status(["Corveil2", "RadiusMethod"]).lastAttemptAt == f.clock.value)
        // B, whose inputs didn't change, keeps its own schedule.
        #expect(f.transport.requests(key: Self.keyB).count == 3)
    }

    @Test func aWorkspaceNameTooLongForCorveilIsLeftOutAndSaidOnce() async throws {
        let f = try fixture()
        let long = String(repeating: "w", count: MachineHeartbeat.maxWorkspaceNameBytes + 1)
        var config = f.config.value
        config.workspaces.append(WorkspaceInfo(
            name: long, uploadSessionLogs: true, gateway: Self.gateway("https://corveil.example", key: Self.keyA)))
        f.config.value = config
        await f.service.tick()

        // A's heartbeat still goes out, with its other workspaces.
        let sentA = try #require(f.transport.requests(key: Self.keyA).first?.httpBody)
        let json = try #require(try JSONSerialization.jsonObject(with: sentA) as? [String: Any])
        let caps = try #require(json["capabilities"] as? [String: Any])
        #expect(caps["workspaces"] as? [String] == ["Corveil", "RadiusMethod"])
        #expect(await f.service.statuses().allSatisfy { $0.lastOKAt == Self.t0 })

        // Said once, naming it; not again on the next beats.
        for _ in 0..<3 {
            f.advance(MachineHeartbeat.interval)
            await f.service.tick()
        }
        let notes = f.logs.value.filter { $0.contains("leaves out") }
        #expect(notes.count == 1)
        #expect(notes.first?.contains(long) == true)
    }

    @Test func aFeatureDisabledPauseIsCheckedAgainHourly() async throws {
        let f = try fixture(answers: [.status(404, Self.featureDisabled)])
        await f.service.tick()
        #expect(f.transport.requests.count == 2)

        // An hour on: one check each. Still off, so still paused, and not
        // logged again.
        f.advance(MachineHeartbeat.pausedRetry)
        await f.service.tick()
        #expect(f.transport.requests.count == 4)
        #expect(f.logs.value.filter { $0.contains("paused") }.count == 2)
        #expect(await f.service.statuses().allSatisfy { $0.paused == "feature_disabled" })

        // The org turns the registry on. Nothing is sent before the next check…
        f.transport.script([.status(201, "{}")])
        f.advance(MachineHeartbeat.pausedRetry - 1)
        await f.service.tick()
        #expect(f.transport.requests.count == 4)
        // …which registers the machine, and the 30 s beat resumes.
        f.advance(1)
        await f.service.tick()
        #expect(f.transport.requests.count == 6)
        let now = f.clock.value
        #expect(await f.service.statuses().allSatisfy { $0.paused == nil && $0.lastError == nil && $0.lastOKAt == now })
        #expect(f.logs.value.filter { $0.contains("registered") }.count == 2)
        f.advance(MachineHeartbeat.interval)
        await f.service.tick()
        #expect(f.transport.requests.count == 8)
    }

    @Test func anUnreadableConfigKeepsEveryPauseAndBackoff() async throws {
        let f = try fixture(answers: [.status(404, Self.featureDisabled)])
        await f.service.tick()
        #expect(f.transport.requests.count == 2)

        // Caught mid-write: not the same as the flag going off.
        f.unreadable.value = true
        f.advance(60)
        #expect(await f.service.tick() == MachineHeartbeatService.unreadableConfigRetry)
        #expect(await f.service.isEnabled)
        #expect(await f.service.statuses().allSatisfy { $0.paused == "feature_disabled" })

        // Readable again: still paused, so nothing is sent, and the flag was
        // never reported off.
        f.unreadable.value = false
        f.advance(MachineHeartbeatService.unreadableConfigRetry)
        await f.service.tick()
        #expect(f.transport.requests.count == 2)
        #expect(await f.service.statuses().allSatisfy { $0.paused == "feature_disabled" })
        #expect(!f.logs.value.contains { $0.contains("is off") })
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

    /// One opted-in workspace whose key is an `op://` reference, and a
    /// service over it with the given resolver.
    static func vaultedService(
        transport: Transport, clock: Box<Date>, resolveSecret: @escaping @Sendable (String) -> String?
    ) throws -> MachineHeartbeatService {
        var config = AppConfig()
        config.workspaces = [WorkspaceInfo(
            name: "Vaulted", uploadSessionLogs: true,
            gateway: WorkspaceGateway(baseURL: "https://corveil.example",
                                      customHeaders: ["x-citadel-api-key": "op://vault/corveil/key"]))]
        try ExperimentFlags.startTrial(.machinesIdentity, now: Self.t0, in: &config)
        let frozen = config
        return MachineHeartbeatService(
            devRoot: "/nonexistent",
            identity: MachineIdentityStore(
                url: FileManager.default.temporaryDirectory.appendingPathComponent("machine-\(UUID().uuidString).json"),
                platformUUID: { nil }, log: { _ in }),
            transport: transport, loadConfig: { _ in frozen }, resolveSecret: resolveSecret,
            now: { clock.value }, hostFacts: { MachineHostFacts(defaultLabel: "h", os: "o", arch: "a", alwaysOn: false) },
            agentKinds: { [] }, crowVersion: { "v" }, log: { _ in })
    }

    @Test func aGatewayWithNoCorveilKeyIsNotRetried() async throws {
        // An opted-in workspace on a gateway that carries no Corveil key
        // header will never resolve: only an `op://` key that failed is
        // retried. The vaulted one here resolves, so nothing is pending.
        let calls = Box(0)
        let clock = Box(Self.t0)
        var config = AppConfig()
        config.workspaces = [
            WorkspaceInfo(name: "Vaulted", uploadSessionLogs: true,
                          gateway: WorkspaceGateway(baseURL: "https://corveil.example",
                                                    customHeaders: ["x-citadel-api-key": "op://vault/corveil/key"])),
            WorkspaceInfo(name: "OtherGateway", uploadSessionLogs: true,
                          gateway: WorkspaceGateway(baseURL: "https://llm.example",
                                                    customHeaders: ["x-team": "platform"])),
        ]
        try ExperimentFlags.startTrial(.machinesIdentity, now: Self.t0, in: &config)
        let frozen = config
        let transport = Transport([.status(200, "{}")])
        let service = MachineHeartbeatService(
            devRoot: "/nonexistent",
            identity: MachineIdentityStore(
                url: FileManager.default.temporaryDirectory.appendingPathComponent("machine-\(UUID().uuidString).json"),
                platformUUID: { nil }, log: { _ in }),
            transport: transport, loadConfig: { _ in frozen },
            resolveSecret: { _ in calls.value += 1; return "sk-citadel-TESTTESTTEST-A" },
            now: { clock.value }, hostFacts: { MachineHostFacts(defaultLabel: "h", os: "o", arch: "a", alwaysOn: false) },
            agentKinds: { [] }, crowVersion: { "v" }, log: { _ in })

        await service.tick()
        #expect(calls.value == 1)
        clock.value = Self.t0.addingTimeInterval(MachineHeartbeatService.unresolvedRetry)
        await service.tick()
        #expect(calls.value == 1)

        let spaced = WorkspaceGateway(baseURL: "https://corveil.example", customHeaders: ["X-Citadel-API-Key": " op://v/i/f "])
        #expect(MachineHeartbeatService.hasKeyReference(spaced))
        #expect(!MachineHeartbeatService.hasKeyReference(
            WorkspaceGateway(baseURL: "https://corveil.example", customHeaders: ["x-citadel-api-key": "Bearer sk-x"])))
        #expect(!MachineHeartbeatService.hasKeyReference(
            WorkspaceGateway(baseURL: " ", customHeaders: ["x-citadel-api-key": "op://v/i/f"])))
    }

    /// Whether `condition` comes true within about ten seconds.
    func eventually(_ condition: () async -> Bool) async -> Bool {
        for _ in 0..<1000 {
            if await condition() { return true }
            try? await Task.sleep(for: .milliseconds(10))
        }
        return await condition()
    }

    /// Acme on gateway A with a plain key, Beta on gateway B with an `op://`
    /// key, and a heartbeat over them with the given resolver.
    static func twoGatewayService(
        transport: Transport, clock: Box<Date>,
        acmeKey: String = "Bearer \(keyA)", betaKey: String = "op://Private/beta/key",
        resolveSecret: @escaping @Sendable (String) -> String?
    ) throws -> MachineHeartbeatService {
        var config = AppConfig()
        config.workspaces = [
            WorkspaceInfo(name: "Acme", uploadSessionLogs: true, gateway: WorkspaceGateway(
                baseURL: "https://corveil.example", customHeaders: ["x-citadel-api-key": acmeKey])),
            WorkspaceInfo(name: "Beta", uploadSessionLogs: true, gateway: WorkspaceGateway(
                baseURL: "https://corveil-b.example", customHeaders: ["x-citadel-api-key": betaKey])),
        ]
        try ExperimentFlags.startTrial(.machinesIdentity, now: Self.t0, in: &config)
        let frozen = config
        return MachineHeartbeatService(
            devRoot: "/nonexistent",
            identity: MachineIdentityStore(
                url: FileManager.default.temporaryDirectory.appendingPathComponent("machine-\(UUID().uuidString).json"),
                platformUUID: { nil }, log: { _ in }),
            transport: transport, loadConfig: { _ in frozen }, resolveSecret: resolveSecret,
            now: { clock.value }, hostFacts: { MachineHostFacts(defaultLabel: "h", os: "o", arch: "a", alwaysOn: false) },
            agentKinds: { [] }, crowVersion: { "v" }, log: { _ in })
    }

    @Test func oneGatewaysRejectedKeyLeavesAnotherGatewaysVaultedKeyAlone() async throws {
        // B's `op://` key is read on the first pass. Then 1Password locks
        // and A's plain key is revoked (401): B keeps the key it read and
        // its heartbeat, and its reference isn't read again.
        let reads = Box(0)
        let locked = Box(false)
        let clock = Box(Self.t0)
        let transport = Transport([.status(200, "{}")])
        let service = try Self.twoGatewayService(transport: transport, clock: clock) { _ in
            reads.value += 1
            return locked.value ? nil : Self.keyB
        }
        await service.tick()
        #expect(transport.requests(key: Self.keyB).count == 1)
        #expect(reads.value == 1)

        locked.value = true
        transport.answer(key: Self.keyA, with: .status(
            401, #"{"error":{"message":"invalid key","type":"authentication_error"}}"#))
        for pass in 1...4 {
            clock.value = Self.t0.addingTimeInterval(MachineHeartbeat.interval * Double(pass))
            await service.tick()
        }
        #expect(transport.requests(key: Self.keyB).count == 5)
        #expect(reads.value == 1)
    }

    /// Whether B's key is an `op://` reference too, read while A's (which
    /// sorts first) waits.
    @Test(arguments: [false, true])
    func aKeyReadThatTakesLongHoldsUpNoHeartbeat(betaVaulted: Bool) async throws {
        // A's `op://` read doesn't return (1Password locked, `op read`
        // waiting out its timeout); B, with a plain key or its own `op://`
        // key, is sent meanwhile, as crowd's loop runs it.
        let slowRead = DispatchSemaphore(value: 0)
        let clock = Box(Self.t0)
        let transport = Transport([.status(200, "{}")])
        let service = try Self.twoGatewayService(
            transport: transport, clock: clock, acmeKey: "op://Private/acme/key",
            betaKey: betaVaulted ? "op://Private/beta/key" : "Bearer \(Self.keyB)"
        ) { reference in
            guard reference == "op://Private/beta/key" else {
                slowRead.wait()
                return nil
            }
            return Self.keyB
        }
        #expect(await eventually {
            _ = await service.tick(waitForKeys: false)
            return transport.requests(key: Self.keyB).count == 1
        })
        // Released before the test ends: the read's thread waits otherwise.
        slowRead.signal()
    }

    @Test func aRejectedKeyIsReadAgainAndNoOtherIs() {
        // Two references read once. A 401 to one key has that reference
        // read again, never the other. The rejected key is used until a read
        // replaces it (its gateway keeps its backoff); a read that fails is
        // tried again after the retry wait, and one that returns the same
        // key isn't read again until the next 401.
        let clock = Box(Self.t0)
        let reads = Box<[String]>([])
        let vault = Box<[String: String?]>([
            "op://Private/acme/key": Self.keyA, "op://Private/beta/key": Self.keyB,
        ])
        let keys = GatewayKeys(resolve: { ref in
            reads.value.append(ref)
            return vault.value[ref] ?? nil
        }, now: { clock.value })
        var config = AppConfig()
        config.workspaces = [
            WorkspaceInfo(name: "Acme", uploadSessionLogs: true, gateway: WorkspaceGateway(
                baseURL: "https://corveil.example", customHeaders: ["x-citadel-api-key": "op://Private/acme/key"])),
            WorkspaceInfo(name: "Beta", uploadSessionLogs: true, gateway: WorkspaceGateway(
                baseURL: "https://corveil-b.example", customHeaders: ["x-citadel-api-key": "op://Private/beta/key"])),
        ]
        var resolution = keys.destinations(in: config)
        #expect(resolution.list.isEmpty)
        #expect(!resolution.unresolved)
        keys.read(resolution.toRead)
        resolution = keys.destinations(in: config)
        #expect(resolution.list.map(\.apiKey) == [Self.keyB, Self.keyA])
        #expect(resolution.toRead.isEmpty)

        // 1Password locks; A's key is rejected.
        vault.value = [:]
        keys.reject(Self.keyA)
        resolution = keys.destinations(in: config)
        #expect(resolution.toRead == ["op://Private/acme/key"])
        reads.value = []
        keys.read(resolution.toRead)
        #expect(reads.value == ["op://Private/acme/key"])
        resolution = keys.destinations(in: config)
        #expect(resolution.list.map(\.apiKey) == [Self.keyB, Self.keyA])
        #expect(!resolution.unresolved)
        #expect(resolution.toRead.isEmpty)

        // Read again once the retry wait is over; the same key back stops
        // the reads until the next 401.
        clock.value = Self.t0.addingTimeInterval(MachineHeartbeatService.unresolvedRetry)
        vault.value = ["op://Private/acme/key": Self.keyA]
        resolution = keys.destinations(in: config)
        #expect(resolution.toRead == ["op://Private/acme/key"])
        keys.read(resolution.toRead)
        resolution = keys.destinations(in: config)
        #expect(resolution.toRead.isEmpty)

        // Rotated in the vault: the next 401 picks the new key up.
        vault.value = ["op://Private/acme/key": "sk-citadel-TESTTESTTEST-new"]
        keys.reject(Self.keyA)
        keys.read(keys.destinations(in: config).toRead)
        resolution = keys.destinations(in: config)
        #expect(resolution.list.map(\.apiKey) == [Self.keyB, "sk-citadel-TESTTESTTEST-new"])
        #expect(resolution.toRead.isEmpty)
        #expect(!resolution.unresolved)

        // A reference never read that fails counts as unresolved.
        config.workspaces.append(WorkspaceInfo(
            name: "Gamma", uploadSessionLogs: true, gateway: WorkspaceGateway(
                baseURL: "https://corveil-c.example",
                customHeaders: ["x-citadel-api-key": "op://Private/gamma/key"])))
        keys.read(keys.destinations(in: config).toRead)
        resolution = keys.destinations(in: config)
        #expect(resolution.unresolved)
        #expect(resolution.list.count == 2)
    }

    @Test func aRejectedKeyIsMatchedWhicheverFormTheVaultHolds() {
        // The vault holds `Bearer sk-…`; the destination carries the bare
        // key, and that's what a 401 rejects.
        let keys = GatewayKeys(resolve: { _ in "Bearer \(Self.keyA)" }, now: { Self.t0 })
        var config = AppConfig()
        config.workspaces = [WorkspaceInfo(name: "Acme", uploadSessionLogs: true, gateway: WorkspaceGateway(
            baseURL: "https://corveil.example", customHeaders: ["x-citadel-api-key": "op://Private/acme/key"]))]
        keys.read(keys.destinations(in: config).toRead)
        let resolution = keys.destinations(in: config)
        #expect(resolution.list.map(\.apiKey) == [Self.keyA])
        keys.reject(Self.keyA)
        #expect(keys.destinations(in: config).toRead == ["op://Private/acme/key"])
    }

    @Test func aRejectedKeyKeepsItsGatewaysBackoffWhileItIsReadAgain() async throws {
        // As crowd's loop runs it, not waiting for reads: after a 401 the key
        // is read again in the background and used meanwhile, so the gateway
        // keeps its backoff. A vault that still holds the revoked key doesn't
        // have the gateway sent to on the next pass as if it were new.
        let calls = Box(0)
        let clock = Box(Self.t0)
        let transport = Transport([.status(401, #"{"error":{"message":"invalid key","type":"authentication_error"}}"#)])
        let service = try Self.vaultedService(transport: transport, clock: clock) { _ in
            calls.value += 1
            return "sk-citadel-TESTTESTTEST-old"
        }
        await service.tick()
        #expect(transport.requests.count == 1)

        clock.value = Self.t0.addingTimeInterval(30)
        _ = await service.tick(waitForKeys: false)
        #expect(await eventually { calls.value == 2 })
        _ = await service.tick(waitForKeys: false)
        _ = await service.tick(waitForKeys: false)
        #expect(transport.requests.count == 1)
        #expect(calls.value == 2)
    }

    /// The vault item's form: a bare key, or one with its `Bearer ` scheme,
    /// as a Corveil gateway stores it.
    @Test(arguments: ["", "Bearer "])
    func a401ReadsTheKeyAgainSoARotatedKeyIsPickedUp(stored scheme: String) async throws {
        let calls = Box(0)
        let vault = Box(scheme + "sk-citadel-TESTTESTTEST-old")
        let clock = Box(Self.t0)
        let unauthorized = Transport.Answer.status(401, #"{"error":{"message":"invalid key","type":"authentication_error"}}"#)
        let transport = Transport([unauthorized])
        let service = try Self.vaultedService(transport: transport, clock: clock) { _ in
            calls.value += 1
            return vault.value
        }

        await service.tick()
        #expect(calls.value == 1)
        #expect(transport.requests.count == 1)

        // The next pass reads the key again. Unchanged, the destination keeps
        // its backoff: nothing is sent before it is due.
        clock.value = Self.t0.addingTimeInterval(30)
        await service.tick()
        #expect(calls.value == 2)
        #expect(transport.requests.count == 1)

        // Rotated in the vault behind the same reference, so the config never
        // changes. The old key's next 401 has the new one read and used.
        vault.value = scheme + "sk-citadel-TESTTESTTEST-new"
        transport.script([unauthorized, .status(200, "{}")])
        clock.value = Self.t0.addingTimeInterval(60)
        await service.tick()
        #expect(transport.requests.count == 2)
        clock.value = Self.t0.addingTimeInterval(90)
        await service.tick()
        #expect(calls.value == 3)
        #expect(transport.requests.count == 3)
        #expect(transport.requests.last?.value(forHTTPHeaderField: "Authorization")
            == "Bearer sk-citadel-TESTTESTTEST-new")

        // Healthy: the key isn't read on every pass.
        clock.value = Self.t0.addingTimeInterval(120)
        await service.tick()
        #expect(calls.value == 3)
        #expect(transport.requests.count == 4)
    }

    @Test func statusAnswersWhileAKeyIsBeingRead() async throws {
        let entered = DispatchSemaphore(value: 0)
        let release = DispatchSemaphore(value: 0)
        let timedOut = Box(false)
        let clock = Box(Self.t0)
        let transport = Transport([.status(200, "{}")])
        let service = try Self.vaultedService(transport: transport, clock: clock) { _ in
            entered.signal()
            release.wait()
            return "sk-citadel-TESTTESTTEST-A"
        }

        let pass = Task { await service.tick() }
        await withCheckedContinuation { (done: CheckedContinuation<Void, Never>) in
            DispatchQueue.global().async { entered.wait(); done.resume() }
        }
        // A read the actor waits on would hold `statuses()` until this fires,
        // which fails the test instead of hanging it.
        DispatchQueue.global().asyncAfter(deadline: .now() + 5) {
            timedOut.value = true
            release.signal()
        }
        _ = await service.statuses()
        #expect(!timedOut.value, "statuses() waited for the key read")
        release.signal()
        await pass.value
        #expect(transport.requests.first?.value(forHTTPHeaderField: "Authorization") == "Bearer sk-citadel-TESTTESTTEST-A")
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

    // MARK: Dispatch (crow#1824)

    @Test func theHeartbeatSaysWhetherThisMachineTakesDispatchOnlyWhileItsFlagIsOn() async throws {
        let f = try fixture()
        try f.identity.setDispatch(MachineDispatchSettings(
            enabled: true, workspaces: ["Acme", "RadiusMethod"], kinds: [.review, .work]))
        await f.service.tick()
        // machines.dispatch off: no dispatch block at all.
        for body in try f.bodies() {
            #expect((body["capabilities"] as? [String: Any])?["dispatch"] == nil)
        }

        var config = f.config.value
        try ExperimentFlags.startTrial(.machinesDispatch, now: f.clock.value, in: &config)
        f.config.value = config
        f.advance(MachineHeartbeat.interval)
        let before = f.transport.requests.count
        await f.service.tick()
        let bodies = try Array(f.bodies().dropFirst(before))
        #expect(bodies.count == 2)
        let adverts = bodies.compactMap { ($0["capabilities"] as? [String: Any])?["dispatch"] as? [String: Any] }
        #expect(adverts.count == 2)
        // Each destination hears only about its own opted-in workspaces.
        let workspaces = Set(adverts.map { ($0["workspaces"] as? [String]) ?? [] })
        #expect(workspaces == [["RadiusMethod"], ["Acme"]])
        #expect(adverts.allSatisfy { $0["enabled"] as? Bool == true && $0["kinds"] as? [String] == ["review", "work"] })

        // Disabled: the block says so and names nothing.
        try f.identity.setDispatch(MachineDispatchSettings(enabled: false, workspaces: ["Acme"], kinds: [.work]))
        f.advance(MachineHeartbeat.interval)
        let mark = f.transport.requests.count
        await f.service.tick()
        for body in try f.bodies().dropFirst(mark) {
            let advert = try #require((body["capabilities"] as? [String: Any])?["dispatch"] as? [String: Any])
            #expect(advert["enabled"] as? Bool == false)
            #expect(advert["workspaces"] as? [String] == [])
        }
    }

    @Test func dispatchSetEnablesValidatesAndDisables() async throws {
        let f = try fixture(flagOn: false)
        let config = f.config
        let handlers = makeMachineDispatchHandlers(
            identity: f.identity, service: nil, devRoot: "/nonexistent", transport: f.transport,
            loadConfig: { _ in config.value }, resolveSecret: { _ in nil }, defaultLabel: { "studio" })
        var out = try await handlers["machine-dispatch-get"]!([:])
        #expect(out["enabled"] == .bool(false))
        #expect(out["settings"] == .null)
        #expect(out["active"] == .bool(false))
        #expect(out["idle_reason"] == .string("machines.dispatch is off"))

        out = try await handlers["machine-dispatch-set"]!([
            "enabled": .bool(true), "workspaces": .string("Acme, Corveil"), "kinds": .array([.string("review")]),
            "per_hour": .int(3),
        ])
        #expect(out["enabled"] == .bool(true))
        let settings = try #require(f.identity.current().dispatch)
        #expect(settings.workspaces == ["Acme", "Corveil"])
        #expect(settings.kinds == [.review])
        #expect(settings.perHour == 3)
        #expect(settings.maxConcurrent == MachineDispatchSettings.defaultMaxConcurrent)
        // The flags are off: enabling says so.
        #expect(out["warning"]?.stringValue?.contains("crow flag on machines.dispatch") == true)

        // A workspace this machine doesn't have, or an unknown kind, is refused.
        await #expect(throws: (any Error).self) {
            _ = try await handlers["machine-dispatch-set"]!([
                "enabled": .bool(true), "workspaces": .string("Nope"), "kinds": .string("work"),
            ])
        }
        await #expect(throws: (any Error).self) {
            _ = try await handlers["machine-dispatch-set"]!([
                "enabled": .bool(true), "workspaces": .string("Acme"), "kinds": .string("deploy"),
            ])
        }
        #expect(f.identity.current().dispatch == settings)

        // Disable keeps the lists for the next enable.
        out = try await handlers["machine-dispatch-set"]!(["enabled": .bool(false)])
        #expect(out["enabled"] == .bool(false))
        #expect(f.identity.current().dispatch?.workspaces == ["Acme", "Corveil"])
        out = try await handlers["machine-dispatch-set"]!(["enabled": .bool(true)])
        #expect(f.identity.current().dispatch?.enabled == true)
        #expect(f.identity.current().dispatch?.kinds == [.review])
        #expect(!"\(out)".contains("TESTTESTTEST"))
    }

    /// Corveil answers the same `feature_disabled` for every switch, so the
    /// error names the one behind the route that was asked.
    @Test func anErrorNamesTheCorveilSwitchThatIsOff() async throws {
        let machine = #"{"machines":[{"machine_uid":"AAAA0000-0000-4000-8000-000000000001","label":"Studio"}]}"#
        func handlers(_ answers: [Transport.Answer]) throws -> [String: CommandRouter.Handler] {
            let f = try fixture(flagOn: false, answers: answers)
            let config = f.config
            return makeMachineDispatchHandlers(
                identity: f.identity, service: nil, devRoot: "/nonexistent", transport: f.transport,
                loadConfig: { _ in config.value }, resolveSecret: { _ in nil })
        }
        func message(_ body: () async throws -> [String: JSONValue]) async -> String {
            do { return "no error: \(try await body())" } catch { return error.localizedDescription }
        }
        let off = Transport.Answer.status(404, Self.featureDisabled)
        let send: [String: JSONValue] = [
            "workspace": .string("Acme"), "host": .string("Studio"), "url": .string("https://github.com/acme/widgets/pull/3"),
        ]
        // The registry is off: looking the label up fails, before any send.
        let registry = try handlers([off])
        var text = await message { try await registry["dispatch-send"]!(send) }
        #expect(text.contains("crow_machines") && !text.contains("dispatch"), "\(text)")
        let listed = try await registry["machines-list"]!([:])
        #expect("\(listed["errors"] ?? .null)".contains("crow_machines"))
        // The registry is on and dispatch is off.
        let dispatch = try handlers([.status(200, machine), off])
        text = await message { try await dispatch["dispatch-send"]!(send) }
        #expect(text.contains("crow_dispatch") && !text.contains("crow_machines"), "\(text)")
        // Reading a run is behind no switch of its own, and a 404 there means unknown.
        let forbidden = try handlers([.status(403, Self.featureDisabled)])
        text = await message {
            try await forbidden["dispatch-get"]!(["run_id": .string("0b5c6a52-5f0e-4a43-9a51-6f1f0c2d9e10")])
        }
        #expect(text.contains("a Corveil feature") && !text.contains("crow_"), "\(text)")
    }

    @Test func dispatchSendQueuesARunForAMachineByLabel() async throws {
        let f = try fixture(flagOn: false, answers: [
            .status(200, #"{"machines":[{"id":"m1","machine_uid":"AAAA0000-0000-4000-8000-000000000001","label":"Studio","online":true,"capabilities":{"workspaces":["Acme"],"agent_kinds":["codex"]}}]}"#),
            .status(201, #"{"run_id":"0b5c6a52-5f0e-4a43-9a51-6f1f0c2d9e10","status":"queued","target":"AAAA0000-0000-4000-8000-000000000001"}"#),
        ])
        let config = f.config
        let handlers = makeMachineDispatchHandlers(
            identity: f.identity, service: nil, devRoot: "/nonexistent", transport: f.transport,
            loadConfig: { _ in config.value }, resolveSecret: { _ in nil })
        let out = try await handlers["dispatch-send"]!([
            "workspace": .string("Acme"), "host": .string("studio"),
            "url": .string("https://github.com/acme/widgets/pull/3"),
        ])
        #expect(out["run_id"] == .string("0b5c6a52-5f0e-4a43-9a51-6f1f0c2d9e10"))
        let requests = f.transport.requests
        #expect(requests.map { $0.url?.path } == ["/api/crow/machines", "/api/crow/dispatch"])
        // Acme's own key, the label resolved to the machine id, the URL as a PR.
        #expect(requests[1].value(forHTTPHeaderField: "Authorization") == "Bearer \(Self.keyB)")
        let body = try #require(try JSONSerialization.jsonObject(with: requests[1].httpBody ?? Data()) as? [String: Any])
        #expect(body["target"] as? String == "AAAA0000-0000-4000-8000-000000000001")
        #expect(body["mode"] as? String == "review")
        #expect(body["pr_url"] as? String == "https://github.com/acme/widgets/pull/3")
        #expect(body["ticket_url"] == nil)
        #expect(body["autonomy"] == nil)

        await #expect(throws: (any Error).self) {
            _ = try await handlers["dispatch-send"]!(["workspace": .string("Acme")])
        }
    }

    @Test func dispatchSendRefusesAnAutonomyItCantSendAndTakesAPromptWithARepoAsWork() async throws {
        let f = try fixture(flagOn: false, answers: [
            .status(201, #"{"run_id":"0b5c6a52-5f0e-4a43-9a51-6f1f0c2d9e10","status":"queued","target":"auto"}"#),
        ])
        let config = f.config
        let handlers = makeMachineDispatchHandlers(
            identity: f.identity, service: nil, devRoot: "/nonexistent", transport: f.transport,
            loadConfig: { _ in config.value }, resolveSecret: { _ in nil })
        let refused: [[String: JSONValue]] = [
            // Not a mode the receiver knows.
            ["url": .string("https://github.com/acme/widgets/issues/3"), "autonomy": .string("fullstop")],
            // Not a work session.
            ["url": .string("https://github.com/acme/widgets/pull/3"), "autonomy": .string("full-stop")],
            ["prompt": .string("Say hello."), "autonomy": .string("full-send")],
            // A repo without a prompt.
            ["url": .string("https://github.com/acme/widgets/issues/3"), "repo": .string("acme/widgets")],
        ]
        for extra in refused {
            await #expect(throws: (any Error).self) {
                _ = try await handlers["dispatch-send"]!(extra.merging(["workspace": .string("Acme")]) { $1 })
            }
        }
        #expect(f.transport.requests.isEmpty)

        _ = try await handlers["dispatch-send"]!([
            "workspace": .string("Acme"), "prompt": .string("Fix the flaky test"), "repo": .string("acme/widgets"),
            "autonomy": .string("full-send"),
        ])
        let body = try #require(
            try JSONSerialization.jsonObject(with: f.transport.requests.last?.httpBody ?? Data()) as? [String: Any])
        #expect(body["mode"] as? String == "work")
        #expect(body["repo"] as? String == "acme/widgets")
        #expect(body["autonomy"] as? String == "full-send")

        // The new words go as ones an older Crow on the other machine knows,
        // where there is one.
        for (word, wire) in [("ship", "full-send"), ("hold", "full-stop"), ("ask", "ask")] {
            _ = try? await handlers["dispatch-send"]!([
                "workspace": .string("Acme"), "url": .string("https://github.com/acme/widgets/issues/3"),
                "autonomy": .string(word),
            ])
            let sent = try #require(
                try JSONSerialization.jsonObject(with: f.transport.requests.last?.httpBody ?? Data()) as? [String: Any])
            #expect(sent["autonomy"] as? String == wire)
        }
    }

    /// `crow machines list`'s machine, registered as Crow mints its id: uppercase.
    static let studio = #"{"machines":[{"id":"7c1e2d3f-0000-4000-8000-0000000000aa","machine_uid":"AAAA0000-0000-4000-8000-000000000001","label":"Studio","online":true}]}"#

    @Test(arguments: [
        "AAAA0000-0000-4000-8000-000000000001", "aaaa0000-0000-4000-8000-000000000001",
        "7C1E2D3F-0000-4000-8000-0000000000AA",
    ])
    func dispatchSendFindsAMachineByIdInAnyCaseAndSendsItAsRegistered(host: String) async throws {
        let f = try fixture(flagOn: false, answers: [
            .status(200, Self.studio),
            .status(201, #"{"run_id":"0b5c6a52-5f0e-4a43-9a51-6f1f0c2d9e10","status":"queued"}"#),
        ])
        let config = f.config
        let handlers = makeMachineDispatchHandlers(
            identity: f.identity, service: nil, devRoot: "/nonexistent", transport: f.transport,
            loadConfig: { _ in config.value }, resolveSecret: { _ in nil })
        _ = try await handlers["dispatch-send"]!([
            "workspace": .string("Acme"), "host": .string(host), "url": .string("https://github.com/acme/widgets/issues/3"),
        ])
        let requests = f.transport.requests
        #expect(requests.map { $0.url?.path } == ["/api/crow/machines", "/api/crow/dispatch"])
        let body = try #require(try JSONSerialization.jsonObject(with: requests[1].httpBody ?? Data()) as? [String: Any])
        // Corveil matches the id by exact text: it goes as registered.
        #expect(body["target"] as? String == "AAAA0000-0000-4000-8000-000000000001")
    }

    @Test func dispatchSendRefusesAnIdNoMachineOnTheGatewayHas() async throws {
        let f = try fixture(flagOn: false, answers: [.status(200, Self.studio)])
        let config = f.config
        let handlers = makeMachineDispatchHandlers(
            identity: f.identity, service: nil, devRoot: "/nonexistent", transport: f.transport,
            loadConfig: { _ in config.value }, resolveSecret: { _ in nil })
        do {
            _ = try await handlers["dispatch-send"]!([
                "workspace": .string("Acme"), "host": .string("BBBB0000-0000-4000-8000-000000000002"),
                "url": .string("https://github.com/acme/widgets/issues/3"),
            ])
            Issue.record("an unknown machine id should have been refused")
        } catch {
            #expect(error.localizedDescription.contains(
                "no machine with id BBBB0000-0000-4000-8000-000000000002 is registered on workspace Acme's"))
        }
        // Nothing was queued.
        #expect(f.transport.requests.map { $0.url?.path } == ["/api/crow/machines"])
    }

    /// Beta, another org's workspace on key B, in a gateway state that
    /// leaves only key A's destination, and what the refusal says.
    static let unusableBeta: [(gateway: WorkspaceGateway?, upload: Bool, reason: String)] = [
        (WorkspaceGateway(baseURL: "https://corveil.example",
                          customHeaders: ["x-citadel-api-key": "op://Private/beta/key"]), true, "op://"),
        (gateway("https://corveil.example", key: keyB), false, "session-log upload"),
        (nil, true, "has no Corveil gateway"),
    ]

    @Test(arguments: 0..<unusableBeta.count)
    func dispatchSendNeverUsesAnotherWorkspacesGateway(index: Int) async throws {
        let f = try fixture(flagOn: false, answers: [
            .status(201, #"{"run_id":"0b5c6a52-5f0e-4a43-9a51-6f1f0c2d9e10","status":"queued","target":"auto"}"#),
        ])
        // Key A's gateway is the only destination left.
        let beta = Self.unusableBeta[index]
        f.config.value.workspaces = [
            WorkspaceInfo(name: "RadiusMethod", uploadSessionLogs: true,
                          gateway: Self.gateway("https://corveil.example", key: Self.keyA)),
            WorkspaceInfo(name: "Beta", uploadSessionLogs: beta.upload, gateway: beta.gateway),
        ]
        let config = f.config
        let handlers = makeMachineDispatchHandlers(
            identity: f.identity, service: nil, devRoot: "/nonexistent", transport: f.transport,
            loadConfig: { _ in config.value }, resolveSecret: { _ in nil })
        for workspace in ["Beta", "Nope"] {
            do {
                _ = try await handlers["dispatch-send"]!([
                    "workspace": .string(workspace), "prompt": .string("BETA SECRET"),
                ])
                Issue.record("dispatch-send for \(workspace) should have been refused")
            } catch {
                let message = error.localizedDescription
                #expect(message.contains("Nothing was sent"), "\(message)")
                #expect(message.contains(workspace == "Beta" ? beta.reason : "isn't configured on this machine"),
                        "\(message)")
            }
        }
        // Nothing reached key A's gateway.
        #expect(f.transport.requests.isEmpty)

        // The workspace on key A still goes through key A, under its configured name.
        _ = try await handlers["dispatch-send"]!(["workspace": .string("radiusmethod"), "prompt": .string("Hello")])
        let request = try #require(f.transport.requests.last)
        #expect(request.value(forHTTPHeaderField: "Authorization") == "Bearer \(Self.keyA)")
        let body = try #require(try JSONSerialization.jsonObject(with: request.httpBody ?? Data()) as? [String: Any])
        #expect(body["workspace"] as? String == "RadiusMethod")
    }

    @Test func dispatchGetAsksTheNextGatewayWhenOneDoesntAnswer() async throws {
        // Two destinations (keys A and B). Whichever is asked first, one
        // that doesn't answer must not hide the run the other holds.
        let run = #"{"id":"0b5c6a52-5f0e-4a43-9a51-6f1f0c2d9e10","status":"succeeded","output":{"session_id":"S1"}}"#
        for (down, up) in [(Self.keyA, Self.keyB), (Self.keyB, Self.keyA)] {
            let f = try fixture(flagOn: false)
            f.transport.answer(key: down, with: .failure(.timedOut))
            f.transport.answer(key: up, with: .status(200, run))
            let config = f.config
            let handlers = makeMachineDispatchHandlers(
                identity: f.identity, service: nil, devRoot: "/nonexistent", transport: f.transport,
                loadConfig: { _ in config.value }, resolveSecret: { _ in nil })
            let out = try await handlers["dispatch-get"]!(["run_id": .string("0b5c6a52-5f0e-4a43-9a51-6f1f0c2d9e10")])
            #expect(out["status"] == .string("succeeded"))
            #expect(f.transport.requests(key: up).count == 1)
        }

        // Every gateway down: the error says so.
        let f = try fixture(flagOn: false, answers: [.failure(.timedOut)])
        let config = f.config
        let handlers = makeMachineDispatchHandlers(
            identity: f.identity, service: nil, devRoot: "/nonexistent", transport: f.transport,
            loadConfig: { _ in config.value }, resolveSecret: { _ in nil })
        await #expect(throws: (any Error).self) {
            _ = try await handlers["dispatch-get"]!(["run_id": .string("0b5c6a52-5f0e-4a43-9a51-6f1f0c2d9e10")])
        }
        #expect(f.transport.requests.count == 2)
    }

    @Test func dispatchGetReadsAnOpKeyOnceEveryFewMinutesNotOnEveryCall() async throws {
        // `crow dispatch` asks every 5 s while it waits: 15 minutes of that.
        let run = #"{"id":"0b5c6a52-5f0e-4a43-9a51-6f1f0c2d9e10","status":"running"}"#
        let f = try fixture(flagOn: false, answers: [.status(200, run)])
        for i in f.config.value.workspaces.indices where f.config.value.workspaces[i].name == "Acme" {
            f.config.value.workspaces[i].gateway = WorkspaceGateway(
                baseURL: "https://corveil.example", customHeaders: ["x-citadel-api-key": "op://Private/corveil/key"])
        }
        let config = f.config
        let reads = Box(0)
        let clock = Box(Date(timeIntervalSince1970: 1_800_000_000))
        let handlers = makeMachineDispatchHandlers(
            identity: f.identity, service: nil, devRoot: "/nonexistent", transport: f.transport,
            loadConfig: { _ in config.value },
            resolveSecret: { ref in
                reads.value += 1
                return ref.hasPrefix("op://") ? Self.keyB : nil
            },
            now: { clock.value })
        for _ in 0..<180 {
            _ = try await handlers["dispatch-get"]!(["run_id": .string("0b5c6a52-5f0e-4a43-9a51-6f1f0c2d9e10")])
            clock.value = clock.value.addingTimeInterval(5)
        }
        // Read at 0, 5 and 10 minutes.
        #expect(reads.value == 3)
    }

    /// Acme (key B, plain) as the fixture has it, plus Beta and Gamma on
    /// other gateways, each with its own `op://` key.
    static func addVaultedGateways(_ f: Fixture) {
        for (name, host) in [("Beta", "corveil-b"), ("Gamma", "corveil-c")] {
            f.config.value.workspaces.append(WorkspaceInfo(
                name: name, uploadSessionLogs: true,
                gateway: WorkspaceGateway(baseURL: "https://\(host).example",
                                          customHeaders: ["x-citadel-api-key": "op://Private/\(name.lowercased())/key"])))
        }
    }

    @Test func dispatchSendReadsOnlyItsOwnWorkspacesKey() async throws {
        // Another org's `op://` reference, slow or locked, can't hold a send
        // up: it isn't read at all.
        let f = try fixture(flagOn: false, answers: [
            .status(201, #"{"run_id":"0b5c6a52-5f0e-4a43-9a51-6f1f0c2d9e10","status":"queued","target":"auto"}"#),
        ])
        Self.addVaultedGateways(f)
        let config = f.config
        let reads = Box<[String]>([])
        let handlers = makeMachineDispatchHandlers(
            identity: f.identity, service: nil, devRoot: "/nonexistent", transport: f.transport,
            loadConfig: { _ in config.value },
            resolveSecret: { ref in
                reads.value.append(ref)
                return "sk-citadel-TESTTESTTEST-\(ref.count)"
            })
        _ = try await handlers["dispatch-send"]!(["workspace": .string("Acme"), "prompt": .string("Hello")])
        #expect(reads.value.isEmpty)
        #expect(f.transport.requests.last?.url?.host == "corveil.example")

        _ = try await handlers["dispatch-send"]!(["workspace": .string("Beta"), "prompt": .string("Hello")])
        #expect(reads.value == ["op://Private/beta/key"])
        #expect(f.transport.requests.last?.url?.host == "corveil-b.example")
    }

    @Test func dispatchGetGivenTheRunsGatewayAsksOnlyItAndReadsNoOtherKey() async throws {
        let run = #"{"id":"0b5c6a52-5f0e-4a43-9a51-6f1f0c2d9e10","status":"running"}"#
        let f = try fixture(flagOn: false, answers: [.status(200, run)])
        Self.addVaultedGateways(f)
        let config = f.config
        let reads = Box<[String]>([])
        let handlers = makeMachineDispatchHandlers(
            identity: f.identity, service: nil, devRoot: "/nonexistent", transport: f.transport,
            loadConfig: { _ in config.value },
            resolveSecret: { ref in
                reads.value.append(ref)
                return nil
            })
        let out = try await handlers["dispatch-get"]!([
            "run_id": .string("0b5c6a52-5f0e-4a43-9a51-6f1f0c2d9e10"), "base_url": .string("https://corveil.example"),
        ])
        #expect(out["status"] == .string("running"))
        #expect(out["base_url"] == .string("https://corveil.example"))
        #expect(reads.value.isEmpty)
        #expect(Set(f.transport.requests.compactMap { $0.url?.host }) == ["corveil.example"])
    }

    @Test func dispatchGetDoesntWaitForAnotherGatewaysKey() async throws {
        // No gateway named (`crow dispatch-status`): every gateway is asked,
        // each in its own task. Beta's `op read` doesn't return (1Password
        // locked); the run on Acme's gateway is reported meanwhile.
        let run = #"{"id":"0b5c6a52-5f0e-4a43-9a51-6f1f0c2d9e10","status":"succeeded","output":{"session_id":"S1"}}"#
        let f = try fixture(flagOn: false, answers: [.status(404, #"{"error":{"message":"not found"}}"#)])
        f.transport.answer(key: Self.keyB, with: .status(200, run))
        Self.addVaultedGateways(f)
        let config = f.config
        let locked = DispatchSemaphore(value: 0)
        let handlers = makeMachineDispatchHandlers(
            identity: f.identity, service: nil, devRoot: "/nonexistent", transport: f.transport,
            loadConfig: { _ in config.value },
            resolveSecret: { ref in
                if ref == "op://Private/beta/key" { locked.wait() }
                return nil
            })
        let answer = Box<[String: JSONValue]?>(nil)
        let get = Task {
            answer.value = try await handlers["dispatch-get"]!(["run_id": .string("0b5c6a52-5f0e-4a43-9a51-6f1f0c2d9e10")])
        }
        #expect(await eventually { answer.value != nil })
        #expect(answer.value?["status"] == .string("succeeded"))
        // Released before the call is awaited: one that waited on the read
        // would never end otherwise.
        locked.signal()
        _ = try await get.value
    }

    @Test func machinesListReadsEachGatewaysKeyInItsOwnTask() async throws {
        // Beta's and Gamma's reads each wait (up to 5 s) for the other to
        // start: read one after another, the first would give up.
        let f = try fixture(flagOn: false, answers: [.status(200, Self.studio)])
        Self.addVaultedGateways(f)
        let config = f.config
        let arrived = Box(0)
        let arriving = NSLock()
        let together = DispatchSemaphore(value: 0)
        let handlers = makeMachineDispatchHandlers(
            identity: f.identity, service: nil, devRoot: "/nonexistent", transport: f.transport,
            loadConfig: { _ in config.value },
            resolveSecret: { ref in
                let count = arriving.withLock {
                    arrived.value += 1
                    return arrived.value
                }
                if count == 2 { together.signal(); together.signal() }
                guard together.wait(timeout: .now() + 5) == .success else { return nil }
                return "sk-citadel-TESTTESTTEST-\(ref.dropFirst(13).prefix(4))"
            })
        let out = try await handlers["machines-list"]!([:])
        let bases = Set((out["machines"]?.arrayValue ?? []).compactMap { $0.objectValue?["base_url"]?.stringValue })
        #expect(bases == ["https://corveil.example", "https://corveil-b.example", "https://corveil-c.example"])
        #expect(out["warning"] == nil)
    }

    @Test func enablingDispatchReadsNoKey() async throws {
        let f = try fixture(flagOn: false)
        Self.addVaultedGateways(f)
        let config = f.config
        let reads = Box(0)
        let handlers = makeMachineDispatchHandlers(
            identity: f.identity, service: nil, devRoot: "/nonexistent", transport: f.transport,
            loadConfig: { _ in config.value },
            resolveSecret: { _ in
                reads.value += 1
                return nil
            })
        let out = try await handlers["machine-dispatch-set"]!([
            "enabled": .bool(true), "workspaces": .string("Acme,Beta"), "kinds": .string("work"),
        ])
        #expect(out["enabled"] == .bool(true))
        #expect(reads.value == 0)
        // Beta uploads to a gateway with a key: no warning that it doesn't.
        #expect(out["warning"]?.stringValue?.contains("doesn't upload session logs") != true)
    }

    @Test func aFailedOpReadIsTriedAgainAfterAMinute() {
        let reads = Box(0)
        let unlocked = Box(false)
        let clock = Box(Date(timeIntervalSince1970: 1_800_000_000))
        let cache = DispatchSecretCache(resolve: { _ in
            reads.value += 1
            return unlocked.value ? "sk-citadel-TESTTESTTEST-A" : nil
        }, now: { clock.value })
        #expect(cache.resolveSecret("op://Private/corveil/key") == nil)
        unlocked.value = true  // 1Password unlocked
        clock.value = clock.value.addingTimeInterval(30)
        #expect(cache.resolveSecret("op://Private/corveil/key") == nil)
        clock.value = clock.value.addingTimeInterval(30)
        #expect(cache.resolveSecret("op://Private/corveil/key") == "sk-citadel-TESTTESTTEST-A")
        #expect(reads.value == 2)
        // Another reference is read on its own.
        #expect(cache.resolveSecret("op://Private/other/key") == "sk-citadel-TESTTESTTEST-A")
        #expect(reads.value == 3)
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
