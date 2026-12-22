import CrowCore
import CrowEngine
import CrowIPC
import CrowPersistence
import Foundation
import Testing
@testable import CrowDaemon

#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

/// crow#1824: the dispatch poller against a fake Corveil (routed by path), an
/// in-memory config, a temp `machine.json` and ledger, and a clock the test
/// moves. Starts go to a recording `invoke`, never to a real RPC. Nothing
/// reaches the network.
@Suite("Machine dispatch (crow#1824)")
struct MachineDispatchServiceTests {
    static let key = "sk-citadel-TESTTESTTEST-A"
    static let keyB = "sk-citadel-TESTTESTTEST-B"
    static let base = "https://corveil.example"
    static let user = "user-owner"
    static let t0 = Date(timeIntervalSince1970: 1_797_000_000)
    /// As `MachineIdentityStore` mints it: `UUID().uuidString`.
    static let machineID = "6F2C1A4E-0D3B-4C5A-9E8F-1A2B3C4D5E6F"

    final class Box<T>: @unchecked Sendable {
        private let lock = NSLock()
        private var _value: T
        init(_ value: T) { _value = value }
        var value: T {
            get { lock.withLock { _value } }
            set { lock.withLock { _value = newValue } }
        }
    }

    /// Corveil's worker-run API, in memory: `runs` are the queued runs (with
    /// their input), a claimed one leaves the listing, and each claim and
    /// completion is recorded.
    final class FakeCorveil: MachineHeartbeatTransport, @unchecked Sendable {
        private let lock = NSLock()
        private var _requests: [URLRequest] = []
        var runs: [String: [String: Any]] = [:]
        var claimed: Set<String> = []
        var completions: [String: [String: Any]] = [:]
        /// An answer for the claim of one run, in place of 200.
        var claimAnswer: [String: (Int, String)] = [:]
        var whoamiUser = MachineDispatchServiceTests.user
        /// Runs queued on one gateway only, by host. Others are on every one.
        var onlyAt: [String: String] = [:]
        /// Runs listed under one key only (its org's), by key. Others are
        /// listed under every key, as Corveil lists a run under every key
        /// of the requester's org.
        var onlyKey: [String: String] = [:]
        /// `whoami`'s `org_id` by key; `org-1` for any other.
        var orgByKey: [String: String] = [:]
        /// This many completions time out before one is answered.
        var completeTimeouts = 0
        /// This many completions land, then their answer is lost.
        var lostCompleteReplies = 0
        /// A completion of a run already completed answers 409.
        var repeatCompletionConflicts = false
        /// Heartbeat and complete answer 401 to anything but the claim's run
        /// token, as a Corveil set to require it does. On by default, so
        /// every test that completes a run shows the token is used.
        var requireRunToken = true
        /// Called with each request as it arrives, before it is answered:
        /// something that changes while crowd waits on Corveil.
        var onRequest: ((URLRequest) -> Void)?
        /// Hosts whose claims get no answer (they time out).
        var claimTimeoutHosts: Set<String> = []
        /// A gate a request waits on before it is answered: a gateway that
        /// answers as slowly as the test likes.
        var hold: ((URLRequest) -> Gate?)?
        /// Keys every request answers 401 to: revoked.
        var rejectedKeys: Set<String> = []

        var requests: [URLRequest] { lock.withLock { _requests } }
        func paths(_ method: String) -> [String] {
            requests.filter { $0.httpMethod == method }.compactMap { $0.url?.path }
        }
        func claims() -> [String] { paths("POST").filter { $0.hasSuffix("/claim") } }

        func perform(_ request: URLRequest) async throws -> (status: Int, body: Data) {
            if let gate = hold?(request) { await gate.wait() }
            return try lock.withLock { try respond(request) }
        }

        private func respond(_ request: URLRequest) throws -> (status: Int, body: Data) {
            _requests.append(request)
            onRequest?(request)
            let path = request.url?.path ?? ""
            let host = request.url?.host ?? ""
            let key = (request.value(forHTTPHeaderField: "Authorization") ?? "").replacingOccurrences(of: "Bearer ", with: "")
            // Heartbeat and complete carry the run token, not a key.
            let runToken = key.hasPrefix("crv_run_")
            func here(_ id: String) -> Bool {
                (onlyAt[id].map { $0 == host } ?? true) && (runToken || (onlyKey[id].map { $0 == key } ?? true))
            }
            func json(_ o: Any) -> Data { (try? JSONSerialization.data(withJSONObject: o)) ?? Data() }
            if rejectedKeys.contains(key) {
                return (401, Data(#"{"error":{"type":"authentication_error","message":"invalid key"}}"#.utf8))
            }
            if path == "/api/auth/whoami" {
                return (200, json(["user_id": whoamiUser, "org_id": orgByKey[key] ?? "org-1"]))
            }
            if path == "/api/worker-runs", request.httpMethod == "GET" {
                // The oldest first, cut to `limit`, as Corveil lists them.
                let limit = URLComponents(url: request.url!, resolvingAgainstBaseURL: false)?.queryItems?
                    .first { $0.name == "limit" }?.value.flatMap(Int.init) ?? 100
                let rows = runs.filter { !claimed.contains($0.key) && here($0.key) }.values
                    .sorted { ($0["created_at"] as! String, $0["id"] as! String) < ($1["created_at"] as! String, $1["id"] as! String) }
                    .prefix(limit)
                    .map { run -> [String: Any] in
                        var row = run
                        row.removeValue(forKey: "input")
                        return row
                    }
                return (200, json(["runs": Array(rows)]))
            }
            let parts = path.split(separator: "/").map(String.init)  // api, worker-runs, id, [verb]
            guard parts.count >= 3, parts[1] == "worker-runs" else { return (404, Data()) }
            let id = parts[2]
            guard let run = runs[id], here(id) else { return (404, Data()) }
            if parts.count == 3 { return (200, json(run)) }
            if requireRunToken, ["heartbeat", "complete"].contains(parts[3]), !runToken {
                return (401, Data(#"{"error":{"type":"unauthorized","message":"run token required"}}"#.utf8))
            }
            let body = request.httpBody.flatMap { try? JSONSerialization.jsonObject(with: $0) as? [String: Any] } ?? [:]
            switch parts[3] {
            case "claim":
                if claimTimeoutHosts.contains(host) { throw URLError(.timedOut) }
                if let (status, text) = claimAnswer[id] { return (status, Data(text.utf8)) }
                if claimed.contains(id) { return (409, Data(#"{"error":{"type":"conflict","message":"claimed"}}"#.utf8)) }
                claimed.insert(id)
                return (200, json(["run_token": "crv_run_TEST", "status": "running"]))
            case "complete":
                if completeTimeouts > 0 {
                    completeTimeouts -= 1
                    throw URLError(.timedOut)
                }
                if repeatCompletionConflicts, completions[id] != nil {
                    return (409, Data(#"{"error":{"type":"conflict","message":"run is not running"}}"#.utf8))
                }
                completions[id] = body
                if lostCompleteReplies > 0 {
                    lostCompleteReplies -= 1
                    runs[id]?["status"] = body["error"] == nil ? "succeeded" : "failed"
                    runs[id]?["output"] = body["output"]
                    throw URLError(.networkConnectionLost)
                }
                return (200, json(["status": body["error"] == nil ? "succeeded" : "failed"]))
            case "heartbeat":
                return (200, json([:]))
            default:
                return (404, Data())
            }
        }
    }

    /// What the service did to crowd.
    final class Recorder: @unchecked Sendable {
        let calls = Box<[(String, [String: JSONValue])]>([])
        let marked = Box<[UUID: String]>([:])
        /// What `findWorkSession` answers.
        let workSession = Box<(id: UUID, name: String)?>(nil)
        let findCalls = Box(0)
        /// The workspace each `findWorkSession` asked for.
        let askedWorkspaces = Box<[String]>([])
        /// Results by RPC method.
        let results = Box<[String: [String: JSONValue]]>([:])
        /// RPCs that throw.
        let failures = Box<[String: String]>([:])
        /// Held until opened, when set.
        let gate = Box<Gate?>(nil)
        /// What `setupFailure` answers: a `start-work` that failed with no
        /// Manager to finish it.
        let setupFailure = Box<(step: String, message: String?)?>(nil)

        func methods() -> [String] { calls.value.map(\.0) }
        func params(_ method: String) -> [String: JSONValue]? { calls.value.first { $0.0 == method }?.1 }

        var effects: MachineDispatchService.Effects {
            .init(
                invoke: { method, params in
                    self.calls.value.append((method, params))
                    if let gate = self.gate.value, method != "set-autonomy" { await gate.wait() }
                    if let message = self.failures.value[method] { throw DispatchRPCFailure(message: message) }
                    if let result = self.results.value[method] { return result }
                    // set-autonomy answers with the mode in force, as the real one does.
                    if method == "set-autonomy" {
                        return ["ok": .bool(true), "autonomy_enabled": .bool(true),
                                "autonomy": params["autonomy"] ?? .null]
                    }
                    return ["ok": .bool(true)]
                },
                findWorkSession: { _, _, workspace in
                    self.findCalls.value += 1
                    self.askedWorkspaces.value.append(workspace)
                    return self.workSession.value
                },
                sessionName: { id in "session-\(id.uuidString.prefix(4))" },
                sessionForRun: { runID in
                    self.marked.value.first { $0.value == runID }.map { ($0.key, "already") }
                },
                mark: { id, runID, _ in self.marked.value[id] = runID },
                setupFailure: { _, _, _ in self.setupFailure.value })
        }
    }

    /// Where sessions land, in place of the workspace folders: an issue goes
    /// to the workspace that claims its repo unless ``issue`` says otherwise,
    /// and every workspace holds a clone of every repo but ``noClone``'s.
    final class PlacementFake: @unchecked Sendable {
        let issue = Box<[String: String]>([:])
        /// `workspace|owner/repo` pairs with no clone.
        let noClone = Box<Set<String>>([])

        func make(_ config: AppConfig) -> DispatchPlacement {
            DispatchPlacement(
                workspaceForIssue: { url in
                    if let placed = self.issue.value[url] { return placed }
                    guard let parsed = try? MCPSpawnURL.parse(url, expecting: .issue) else { return nil }
                    return config.workspace(forRepoSlug: parsed.repo)?.name
                },
                hasClone: { workspace, repo in !self.noClone.value.contains("\(workspace)|\(repo)") })
        }
    }

    actor Gate {
        private var open = false
        private var waiters: [CheckedContinuation<Void, Never>] = []
        func wait() async {
            if open { return }
            await withCheckedContinuation { waiters.append($0) }
        }
        func release() {
            open = true
            waiters.forEach { $0.resume() }
            waiters = []
        }
    }

    struct Fixture {
        let corveil: FakeCorveil
        let recorder: Recorder
        let identity: MachineIdentityStore
        let ledgerURL: URL
        let config: Box<AppConfig>
        let clock: Box<Date>
        let logs: Box<[String]>
        let placement: PlacementFake
        /// What an `op://` key reference resolves to: nil, unresolved.
        let secret: Box<String?>
        /// What one reference resolves to, ahead of `secret`.
        let secrets: Box<[String: String]>
        /// A reference's read waits on its semaphore: a slow `op read`.
        let readHolds: Box<[String: DispatchSemaphore]>
        let ledgerKeep: Int
        let service: MachineDispatchService

        func advance(_ seconds: TimeInterval) { clock.value = clock.value.addingTimeInterval(seconds) }

        /// A fresh service on the same ledger, config and Corveil: crowd restarted.
        func restarted() -> MachineDispatchService {
            MachineDispatchServiceTests.makeService(
                corveil: corveil, recorder: recorder, identity: identity, ledgerURL: ledgerURL, config: config,
                clock: clock, logs: logs, placement: placement, secret: secret, secrets: secrets,
                readHolds: readHolds, ledgerKeep: ledgerKeep)
        }
    }

    static func makeService(
        corveil: FakeCorveil, recorder: Recorder, identity: MachineIdentityStore, ledgerURL: URL,
        config: Box<AppConfig>, clock: Box<Date>, logs: Box<[String]>, placement: PlacementFake,
        secret: Box<String?>, secrets: Box<[String: String]> = Box([:]),
        readHolds: Box<[String: DispatchSemaphore]> = Box([:]), ledgerKeep: Int = DispatchLedger.keep
    ) -> MachineDispatchService {
        MachineDispatchService(
            devRoot: "/nonexistent", identity: identity, ledger: DispatchLedger(url: ledgerURL, keep: ledgerKeep),
            transport: corveil,
            loadConfig: { _ in config.value },
            resolveSecret: { ref in
                readHolds.value[ref]?.wait()
                guard ref.hasPrefix("op://") else { return nil }
                return secrets.value[ref] ?? secret.value
            },
            now: { clock.value },
            sleep: { seconds in clock.value = clock.value.addingTimeInterval(seconds) },
            agentKinds: { ["claude-code", "codex"] }, placement: { _, config in placement.make(config) },
            log: { logs.value.append($0) }, effects: recorder.effects)
    }

    static func workspaces() -> [WorkspaceInfo] {
        let gateway = WorkspaceGateway(baseURL: base, customHeaders: ["x-citadel-api-key": "Bearer \(key)"])
        return [
            WorkspaceInfo(name: "Acme", alwaysInclude: ["acme/widgets"], uploadSessionLogs: true, gateway: gateway),
            WorkspaceInfo(name: "Other", alwaysInclude: ["acme/secret"], uploadSessionLogs: true, gateway: gateway),
        ]
    }

    func fixture(
        dispatchFlag: Bool = true, identityFlag: Bool = true, autonomyFlag: Bool = true,
        settings: MachineDispatchSettings? = MachineDispatchSettings(
            enabled: true, workspaces: ["Acme"], kinds: [.work, .explore, .review, .manager]),
        ledgerKeep: Int = DispatchLedger.keep
    ) throws -> Fixture {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("machine-dispatch-\(UUID().uuidString)")
        let identity = MachineIdentityStore(
            url: dir.appendingPathComponent("machine.json"), platformUUID: { "TEST-PLATFORM-UUID" },
            mint: { UUID(uuidString: Self.machineID)! }, log: { _ in })
        if let settings { try identity.setDispatch(settings) }
        var config = AppConfig()
        config.workspaces = Self.workspaces()
        if dispatchFlag { try ExperimentFlags.startTrial(.machinesDispatch, now: Self.t0, in: &config) }
        if identityFlag { try ExperimentFlags.startTrial(.machinesIdentity, now: Self.t0, in: &config) }
        if autonomyFlag { try ExperimentFlags.startTrial(.sessionAutonomy, now: Self.t0, in: &config) }
        let box = Box(config)
        let clock = Box(Self.t0)
        let logs = Box<[String]>([])
        let corveil = FakeCorveil()
        let recorder = Recorder()
        let ledgerURL = dir.appendingPathComponent("dispatch-runs.json")
        let placement = PlacementFake()
        let secret = Box<String?>(nil)
        let secrets = Box<[String: String]>([:])
        let readHolds = Box<[String: DispatchSemaphore]>([:])
        let service = Self.makeService(
            corveil: corveil, recorder: recorder, identity: identity, ledgerURL: ledgerURL, config: box,
            clock: clock, logs: logs, placement: placement, secret: secret, secrets: secrets,
            readHolds: readHolds, ledgerKeep: ledgerKeep)
        return Fixture(corveil: corveil, recorder: recorder, identity: identity, ledgerURL: ledgerURL, config: box,
                       clock: clock, logs: logs, placement: placement, secret: secret, secrets: secrets,
                       readHolds: readHolds, ledgerKeep: ledgerKeep, service: service)
    }

    /// A queued run with its input. Pinned to this machine unless `routed`.
    static func run(
        _ id: String = UUID().uuidString.lowercased(), routed: Bool = false, workspace: String = "Acme",
        mode: String = "work", ticketURL: String? = "https://github.com/acme/widgets/issues/7",
        prURL: String? = nil, prompt: String? = nil, repo: String? = nil, agent: String? = nil, autonomy: Any? = nil,
        requestedBy: String = user, source: String = "interactive"
    ) -> [String: Any] {
        var input: [String: Any] = [
            "workspace": workspace, "mode": mode, "requested_by": requestedBy, "source": source,
            "target": routed ? "auto" : machineID,
        ]
        if let ticketURL { input["ticket_url"] = ticketURL }
        if let prURL { input["pr_url"] = prURL }
        if let prompt { input["prompt"] = prompt }
        if let repo { input["repo"] = repo }
        if let agent { input["agent"] = agent }
        if let autonomy { input["autonomy"] = autonomy }
        var caps = ["crow", routed ? "ws:\(workspace)" : "host:\(machineID)"]
        if let agent { caps.append("agent:\(agent)") }
        return [
            "id": id, "kind": "crow-session", "status": "queued", "attempts": 0, "required_caps": caps,
            "created_at": "2026-12-21T10:00:00Z", "input": input,
        ]
    }

    @discardableResult
    func queue(_ f: Fixture, _ run: [String: Any]) -> String {
        let id = run["id"] as! String
        f.corveil.runs[id] = run
        return id
    }

    func pass(_ f: Fixture) async {
        await f.service.tick()
        await f.service.drain()
    }

    /// Whether `condition` comes true within about ten seconds.
    func eventually(_ condition: () async -> Bool) async -> Bool {
        for _ in 0..<1000 {
            if await condition() { return true }
            try? await Task.sleep(for: .milliseconds(10))
        }
        return await condition()
    }

    // MARK: - Off

    @Test(arguments: [(false, true, true), (true, false, true), (true, true, false)])
    func aMachineThatIsntOptedInListsAndClaimsNothing(dispatchFlag: Bool, identityFlag: Bool, enabled: Bool) async throws {
        let f = try fixture(
            dispatchFlag: dispatchFlag, identityFlag: identityFlag,
            settings: MachineDispatchSettings(enabled: enabled, workspaces: ["Acme"], kinds: [.work]))
        queue(f, Self.run())
        await pass(f)
        f.advance(60)
        await pass(f)
        #expect(f.corveil.requests.isEmpty)
        #expect(f.recorder.calls.value.isEmpty)
        let status = await f.service.status()
        #expect(status["active"] == .bool(false))
    }

    @Test func noOptInAtAllSendsNothing() async throws {
        let f = try fixture(settings: nil)
        queue(f, Self.run())
        await pass(f)
        #expect(f.corveil.requests.isEmpty)
    }

    // MARK: - Listing

    @Test func listsWithThisMachinesCapsAndTheOwnersKey() async throws {
        let f = try fixture()
        await pass(f)
        let list = try #require(f.corveil.requests.first { $0.url?.path == "/api/worker-runs" })
        let query = try #require(list.url?.query)
        #expect(query.contains("claimable=true"))
        #expect(query.contains("kind=crow-session"))
        // The allowed workspace only, not Other; every installed agent.
        #expect(query.contains("caps=crow,host:\(Self.machineID),ws:Acme,agent:claude-code,agent:codex"))
        #expect(query.contains("limit=25"))
        #expect(list.value(forHTTPHeaderField: "Authorization") == "Bearer \(Self.key)")
        #expect(f.corveil.paths("GET").first == "/api/auth/whoami")
    }

    @Test func aRunThisMachineCanTakeIsFoundHoweverManyOlderOnesWait() async throws {
        // Forty older runs wait for approval in the Inbox (an automation
        // sent them), more than one listing of 25 holds. A newer run the
        // owner sent still starts, and each waiting run is fetched once.
        let f = try fixture()
        for i in 0..<40 {
            var run = Self.run(ticketURL: "https://github.com/acme/widgets/issues/\(i + 100)", source: "automation")
            run["created_at"] = "2026-12-21T09:00:00Z"
            queue(f, run)
        }
        f.recorder.workSession.value = (UUID(), "newer")
        let newer = queue(f, Self.run(ticketURL: "https://github.com/acme/widgets/issues/7"))
        for _ in 0..<3 {
            await pass(f)
            f.advance(15)
        }
        #expect(f.corveil.claimed == [newer])
        #expect(f.recorder.methods() == ["work-on-issue"])
        #expect(f.corveil.paths("GET").filter { $0.hasPrefix("/api/worker-runs/") }.count == 41)
    }

    @Test func theListingAsksForMoreWhileItComesBackFull() {
        typealias S = MachineDispatchService
        #expect(S.nextListLimit(listed: 0, asked: 25) == 25)
        #expect(S.nextListLimit(listed: 3, asked: 25) == 28)
        #expect(S.nextListLimit(listed: 25, asked: 25) == 50)
        #expect(S.nextListLimit(listed: 41, asked: 50) == 66)
        #expect(S.nextListLimit(listed: 400, asked: 400) == 500)
        #expect(S.nextListLimit(listed: 500, asked: 500) == 500)
        #expect(S.nextListLimit(listed: 2, asked: 500) == 27)
    }

    @Test func aRunPassedOverForGoodIsntFetchedAgain() async throws {
        // Tried before (attempts 1): never taken here, so fetched once.
        let f = try fixture()
        var retried = Self.run()
        retried["attempts"] = 1
        let id = queue(f, retried)
        await pass(f)
        f.advance(15)
        await pass(f)
        #expect(f.corveil.paths("GET").filter { $0 == "/api/worker-runs/\(id)" }.count == 1)
        #expect(f.corveil.claims().isEmpty)
    }

    // MARK: - Starting each mode

    @Test func aWorkRunStartsThroughWorkOnIssueAndCompletesWithTheSession() async throws {
        let f = try fixture()
        let session = UUID()
        f.recorder.workSession.value = (session, "acme-7-fix")
        let id = queue(f, Self.run(ticketURL: "https://github.com/acme/widgets/issues/7?x=1", autonomy: "full-stop"))
        await pass(f)

        #expect(f.corveil.claims() == ["/api/worker-runs/\(id)/claim"])
        #expect(f.recorder.methods() == ["work-on-issue", "set-autonomy"])
        let params = try #require(f.recorder.params("work-on-issue"))
        // Rebuilt from its parts: the query is gone.
        #expect(params["url"] == .string("https://github.com/acme/widgets/issues/7"))
        #expect(params["explore"] == .bool(false))
        // start-work sets it up in the run's workspace or nowhere.
        #expect(params["workspace"] == .string("Acme"))
        let origin = try #require(try MCPWriteOrigin.from(params: params))
        #expect(origin.caller.kind == .dispatch)
        #expect(origin.caller.credentialID == UUID(uuidString: id))
        #expect(f.recorder.params("set-autonomy")?["autonomy"] == .string("stop"))
        #expect(f.recorder.params("set-autonomy")?["session_id"] == .string(session.uuidString))
        #expect(f.recorder.marked.value[session] == id)

        let done = try #require(f.corveil.completions[id])
        let output = try #require(done["output"] as? [String: String])
        #expect(output == ["session_id": session.uuidString, "machine_uid": Self.machineID, "session_name": "acme-7-fix"])
        #expect(done["error"] == nil)
        #expect(done["worker_id"] as? String == "crow:\(Self.machineID)")
        #expect(DispatchLedger(url: f.ledgerURL).entry(id)?.state == .completed)
        #expect(f.logs.value.contains { $0.hasPrefix("[dispatch] claimed run \(id)") })
        #expect(f.logs.value.contains { $0.hasPrefix("[dispatch] started run \(id) through work-on-issue") })
    }

    @Test func anExploreRunAsksForExploration() async throws {
        let f = try fixture()
        f.recorder.workSession.value = (UUID(), "explore")
        queue(f, Self.run(mode: "explore"))
        await pass(f)
        #expect(f.recorder.params("work-on-issue")?["explore"] == .bool(true))
    }

    @Test func aReviewRunStartsThroughStartReview() async throws {
        let f = try fixture()
        let session = UUID()
        f.recorder.results.value["start-review"] = ["session_id": .string(session.uuidString)]
        let id = queue(f, Self.run(mode: "review", ticketURL: nil, prURL: "https://github.com/acme/widgets/pull/9/files"))
        await pass(f)
        #expect(f.recorder.methods() == ["start-review"])
        #expect(f.recorder.params("start-review")?["url"] == .string("https://github.com/acme/widgets/pull/9"))
        #expect((f.corveil.completions[id]?["output"] as? [String: String])?["session_id"] == session.uuidString)
        #expect(f.recorder.findCalls.value == 0)
    }

    /// Beta, on another org's gateway (key B) and not opted in to dispatch,
    /// with cross-model review `on` or off.
    func addBeta(_ f: Fixture, crossModelReview: Bool) {
        addBeta(f)
        f.config.value.workspaces[f.config.value.workspaces.count - 1].crossModelReview = crossModelReview
    }

    /// Whether Beta, another org's workspace, has cross-model review on: the
    /// outcome for Acme's review runs must be the same either way.
    @Test(arguments: [false, true])
    func aReviewRunThatNamesAnAgentIsRefusedWhateverAnotherOrgSets(betaCrossModel: Bool) async throws {
        let f = try fixture(settings: MachineDispatchSettings(
            enabled: true, workspaces: ["Acme"], kinds: [.review]))
        addBeta(f, crossModelReview: betaCrossModel)
        let configured = f.config.value.agentKind(for: .review).rawValue
        f.recorder.results.value["start-review"] = ["session_id": .string(UUID().uuidString)]
        func review(_ number: Int, agent: String?) -> String {
            let id = queue(f, Self.run(mode: "review", ticketURL: nil,
                                       prURL: "https://github.com/acme/widgets/pull/\(number)", agent: agent))
            f.corveil.onlyAt[id] = "corveil.example"
            return id
        }
        // Even the agent this machine reviews with: start-review picks it.
        let named = review(3, agent: configured)
        let unnamed = review(4, agent: nil)
        await pass(f)
        let error = try #require(f.corveil.completions[named]?["error"] as? String)
        #expect(error == "refused by this machine (agent): \(MachineDispatchPolicy.reviewAgentReason)")
        #expect(!error.contains("Beta"))
        // Without an agent, the review starts.
        #expect(f.recorder.methods() == ["start-review"])
        #expect(f.recorder.params("start-review")?["url"] == .string("https://github.com/acme/widgets/pull/4"))
        #expect(f.corveil.completions[unnamed]?["error"] == nil)
    }

    @Test func aManagerRunStartsThroughCreateManagerWithItsAgent() async throws {
        let f = try fixture()
        let session = UUID()
        f.recorder.results.value["create-manager"] = ["session_id": .string(session.uuidString), "name": .string("mgr")]
        let id = queue(f, Self.run(mode: "manager", ticketURL: nil, prompt: "Look into the flaky test", agent: "codex"))
        await pass(f)
        let params = try #require(f.recorder.params("create-manager"))
        #expect(params["prompt"] == .string("Look into the flaky test"))
        #expect(params["workspace"] == .string("Acme"))
        #expect(params["agent_kind"] == .string("codex"))
        // create-manager's MCP mode puts the marker on: the origin names the run.
        let origin = try #require(try MCPWriteOrigin.from(params: params))
        #expect(MCPRemoteMarker.prefix(for: origin.caller) == "[via Corveil dispatch: \(id)] ")
        #expect(f.recorder.marked.value[session] == id)
    }

    @Test func aStartTheRPCRefusesFailsTheRun() async throws {
        let f = try fixture()
        f.recorder.failures.value["work-on-issue"] = "The operator has blocked MCP writes to the primary Manager"
        let id = queue(f, Self.run())
        await pass(f)
        let error = try #require(f.corveil.completions[id]?["error"] as? String)
        #expect(error == MachineDispatchService.startFailedForSender(rpc: "work-on-issue"))
        #expect(f.corveil.completions[id]?["retryable"] as? Bool == false)
        let entry = try #require(DispatchLedger(url: f.ledgerURL).entry(id))
        #expect(entry.state == .failed)
        #expect(entry.error == "the session didn't start: The operator has blocked MCP writes to the primary Manager")
    }

    @Test func aStartErrorsLocalPathsAndOtherWorkspacesStayOnThisMachine() async throws {
        // Acme reaches its clone through a worktree of Beta's: the start
        // error names Beta's folder. Acme's org must not see it.
        let f = try ticketlessFixture()
        let local = "git fetch origin failed in /private/tmp/dev/Beta/widgets: could not resolve host"
        f.recorder.failures.value["spawn-child"] = local
        let id = queue(f, Self.run(ticketURL: nil, prompt: "Fix the flaky test", repo: "acme/widgets"))
        await pass(f)
        let error = try #require(f.corveil.completions[id]?["error"] as? String)
        #expect(error == MachineDispatchService.startFailedForSender(rpc: "spawn-child"))
        #expect(!error.contains("/private") && !error.contains("Beta"))
        #expect(DispatchLedger(url: f.ledgerURL).entry(id)?.error == "the session didn't start: \(local)")
        #expect(f.logs.value.contains { $0.contains(local) })
    }

    // MARK: - Refusals

    /// Each local check, as a run that fails it.
    static var refusals: [(check: String, run: [String: Any])] { [
        ("workspace", run(workspace: "Other", ticketURL: "https://github.com/acme/secret/issues/1")),
        ("mode", run(mode: "launch")),
        ("requester", run(requestedBy: "user-someone-else")),
        ("url", run(ticketURL: "https://github.com/acme/secret/issues/1")),
        ("url", run(ticketURL: "https://someone@github.com/acme/widgets/issues/1")),
        ("prompt", run(mode: "manager", ticketURL: nil, prompt: String(repeating: "x", count: 70_000))),
        ("ticketless", run(ticketURL: nil, prompt: "Fix the build", repo: "acme/widgets")),
        ("agent", run(agent: "cursor")),
        ("agent", run(agent: "codex")),
        ("autonomy", run(autonomy: "fullstop")),
        ("autonomy", run(autonomy: ["mode": 3])),
        ("autonomy", run(mode: "manager", ticketURL: nil, prompt: "Say hello.", autonomy: "full-stop")),
    ] }

    @Test(arguments: 0..<refusals.count)
    func aPinnedRunThatFailsACheckIsClaimedAndFailedNamingIt(index: Int) async throws {
        let f = try fixture(settings: MachineDispatchSettings(
            enabled: true, workspaces: ["Acme"], kinds: [.work, .manager]))
        let (check, run) = Self.refusals[index]
        let id = queue(f, run)
        await pass(f)
        #expect(f.recorder.calls.value.isEmpty)
        #expect(f.corveil.claims() == ["/api/worker-runs/\(id)/claim"])
        let error = try #require(f.corveil.completions[id]?["error"] as? String)
        #expect(error.hasPrefix("refused by this machine (\(check)): "))
        #expect(f.corveil.completions[id]?["retryable"] as? Bool == false)
        #expect(DispatchLedger(url: f.ledgerURL).entry(id)?.state == .refused)
        #expect(f.logs.value.contains { $0.hasPrefix("[dispatch] refused run \(id) (\(check))") })
    }

    @Test(arguments: 0..<refusals.count)
    func aRoutedRunThatFailsACheckIsLeftInTheQueue(index: Int) async throws {
        let f = try fixture(settings: MachineDispatchSettings(
            enabled: true, workspaces: ["Acme"], kinds: [.work, .manager]))
        var run = Self.refusals[index].run
        var caps = (run["required_caps"] as? [String] ?? []).filter { !$0.hasPrefix("host:") }
        caps.append("ws:\((run["input"] as? [String: Any])?["workspace"] as? String ?? "Acme")")
        run["required_caps"] = caps
        let id = queue(f, run)
        await pass(f)
        #expect(f.recorder.calls.value.isEmpty)
        #expect(f.corveil.claims().isEmpty)
        #expect(f.corveil.completions.isEmpty)
        #expect(DispatchLedger(url: f.ledgerURL).entry(id) == nil)
        let logged = f.logs.value.filter { $0.contains("run \(id)") }
        #expect(logged.count == 1)
        // Looked at once: a later poll neither reads it again nor logs it again.
        let reads = f.corveil.paths("GET").filter { $0.hasSuffix(id) }.count
        f.advance(15)
        await pass(f)
        #expect(f.corveil.paths("GET").filter { $0.hasSuffix(id) }.count == reads)
        #expect(f.logs.value.filter { $0.contains("run \(id)") }.count == 1)
    }

    @Test func aRoutedRunLeftInTheQueueIsLookedAtAgainOnceItsCauseMayHaveChanged() async throws {
        let f = try fixture(settings: MachineDispatchSettings(enabled: true, workspaces: ["Acme"], kinds: [.work]))
        f.recorder.results.value["create-manager"] = ["session_id": .string(UUID().uuidString), "name": .string("m")]
        let id = queue(f, Self.run(routed: true, mode: "manager", ticketURL: nil, prompt: "Say hello."))
        func reads() -> Int { f.corveil.paths("GET").filter { $0.hasSuffix(id) }.count }
        func lines() -> Int { f.logs.value.filter { $0.contains("run \(id) left in the queue") }.count }
        await pass(f)
        #expect(reads() == 1)
        #expect(lines() == 1)

        // Nothing it was decided on changed: read again every five minutes
        // (a clone made since isn't in the config), logged once.
        for _ in 0..<19 {
            f.advance(15)
            await pass(f)
        }
        #expect(reads() == 1)
        f.advance(15)
        await pass(f)
        #expect(reads() == 2)
        #expect(lines() == 1)
        #expect(f.corveil.claims().isEmpty)

        // The operator allows manager runs: the next poll takes it.
        try f.identity.setDispatch(MachineDispatchSettings(
            enabled: true, workspaces: ["Acme"], kinds: [.work, .manager]))
        f.advance(15)
        await pass(f)
        #expect(f.recorder.methods() == ["create-manager"])
        #expect(f.corveil.claims().count == 1)
        #expect(f.corveil.completions[id]?["error"] == nil)
    }

    @Test func theHourlyBudgetRefusesAPinnedRunAndHoldsARoutedOne() async throws {
        let f = try fixture(settings: MachineDispatchSettings(
            enabled: true, workspaces: ["Acme"], kinds: [.work], perHour: 1))
        f.recorder.workSession.value = (UUID(), "first")
        queue(f, Self.run())
        await pass(f)
        #expect(f.recorder.methods() == ["work-on-issue"])

        f.recorder.workSession.value = nil
        let routed = queue(f, Self.run(routed: true, ticketURL: "https://github.com/acme/widgets/issues/8"))
        let pinned = queue(f, Self.run(ticketURL: "https://github.com/acme/widgets/issues/9"))
        f.advance(15)
        await pass(f)
        #expect(f.recorder.methods() == ["work-on-issue"])
        #expect((f.corveil.completions[pinned]?["error"] as? String)?.hasPrefix("refused by this machine (hourly-budget)") == true)
        #expect(f.corveil.completions[routed] == nil)
        #expect(!f.corveil.claimed.contains(routed))

        // An hour on, the routed one starts.
        f.recorder.workSession.value = (UUID(), "later")
        f.advance(3600)
        await pass(f)
        #expect(f.corveil.claimed.contains(routed))
        #expect(f.recorder.methods() == ["work-on-issue", "work-on-issue"])
    }

    @Test func theHourlyBudgetCountsRunsThatAreStillStarting() async throws {
        // One start left in the hour and two routed runs in one poll. The
        // first one's RPC hasn't answered when the second is looked at, so it
        // has no startedAt yet; it must count anyway, or both would start.
        let f = try fixture(settings: MachineDispatchSettings(
            enabled: true, workspaces: ["Acme"], kinds: [.work], maxConcurrent: 10, perHour: 2))
        f.recorder.workSession.value = (UUID(), "first")
        queue(f, Self.run(ticketURL: "https://github.com/acme/widgets/issues/1"))
        await pass(f)
        #expect(f.recorder.methods() == ["work-on-issue"])

        let gate = Gate()
        f.recorder.gate.value = gate
        let a = queue(f, Self.run(routed: true, ticketURL: "https://github.com/acme/widgets/issues/2"))
        let b = queue(f, Self.run(routed: true, ticketURL: "https://github.com/acme/widgets/issues/3"))
        f.advance(15)
        await f.service.tick()
        #expect(f.corveil.claimed.intersection([a, b]).count == 1)
        #expect(f.logs.value.contains { $0.contains("waits (hourly-budget)") })
        await gate.release()
        await f.service.drain()
        #expect(f.recorder.methods() == ["work-on-issue", "work-on-issue"])
        #expect(f.corveil.claimed.intersection([a, b]).count == 1)
    }

    @Test func theConcurrencyCapHoldsARunForALaterPoll() async throws {
        let f = try fixture(settings: MachineDispatchSettings(
            enabled: true, workspaces: ["Acme"], kinds: [.work], maxConcurrent: 1))
        let gate = Gate()
        f.recorder.gate.value = gate
        f.recorder.workSession.value = (UUID(), "s")
        let first = queue(f, Self.run(ticketURL: "https://github.com/acme/widgets/issues/1"))
        await f.service.tick()
        // Pinned this time: over the cap it still waits rather than failing.
        let second = queue(f, Self.run(ticketURL: "https://github.com/acme/widgets/issues/2"))
        f.advance(15)
        await f.service.tick()
        #expect(f.corveil.claimed == [first])
        #expect(f.corveil.completions[second] == nil)
        await gate.release()
        await f.service.drain()
        f.advance(15)
        await pass(f)
        #expect(f.corveil.claimed == [first, second])
    }

    // MARK: - Tenancy

    /// Beta, another org's workspace, on gateway B with its own key.
    func addBeta(_ f: Fixture) {
        let gatewayB = WorkspaceGateway(
            baseURL: "https://corveil-b.example", customHeaders: ["x-citadel-api-key": "Bearer \(Self.keyB)"])
        f.config.value.workspaces.append(WorkspaceInfo(
            name: "Beta", alwaysInclude: ["beta/app"], uploadSessionLogs: true, gateway: gatewayB))
    }

    @Test func oneOrgsRunsDontSpendAnotherOrgsHourlyBudgetOrShowInItsRefusal() async throws {
        // Acme on gateway A and Beta on gateway B, one start an hour each.
        let f = try fixture(settings: MachineDispatchSettings(
            enabled: true, workspaces: ["Acme", "Beta"], kinds: [.work], perHour: 1))
        addBeta(f)
        f.recorder.workSession.value = (UUID(), "acme-1")
        let fromA = queue(f, Self.run(ticketURL: "https://github.com/acme/widgets/issues/1"))
        f.corveil.onlyAt[fromA] = "corveil.example"
        await pass(f)
        #expect(f.corveil.completions[fromA]?["error"] == nil)

        // A spent its hour; B's first run still starts.
        f.recorder.workSession.value = (UUID(), "beta-1")
        let fromB = queue(f, Self.run(workspace: "Beta", ticketURL: "https://github.com/beta/app/issues/1"))
        f.corveil.onlyAt[fromB] = "corveil-b.example"
        f.advance(15)
        await pass(f)
        #expect(f.recorder.methods() == ["work-on-issue", "work-on-issue"])
        #expect(f.corveil.completions[fromB]?["error"] == nil)

        // B's second is refused, counting B's own start only.
        let secondB = queue(f, Self.run(workspace: "Beta", ticketURL: "https://github.com/beta/app/issues/2"))
        f.corveil.onlyAt[secondB] = "corveil-b.example"
        f.advance(15)
        await pass(f)
        let error = try #require(f.corveil.completions[secondB]?["error"] as? String)
        #expect(error == "refused by this machine (hourly-budget): this machine started or is starting 1 sessions "
            + "dispatched through this gateway in the last hour (its limit is 1 per gateway)")
        #expect(f.recorder.methods() == ["work-on-issue", "work-on-issue"])
    }

    @Test func aStartCountsTowardItsGatewaysBudgetHoweverManyRunsFinishAfterIt() async throws {
        // One start an hour, and a ledger with room for three finished
        // entries. Beta starts one run on gateway B, then gateway A refuses
        // five: B's start is still in the ledger, so B's next run is refused.
        let f = try fixture(settings: MachineDispatchSettings(
            enabled: true, workspaces: ["Acme", "Beta"], kinds: [.work], perHour: 1), ledgerKeep: 3)
        addBeta(f)
        f.recorder.workSession.value = (UUID(), "beta-1")
        let fromB = queue(f, Self.run(workspace: "Beta", ticketURL: "https://github.com/beta/app/issues/1"))
        f.corveil.onlyAt[fromB] = "corveil-b.example"
        await pass(f)
        #expect(f.corveil.completions[fromB]?["error"] == nil)

        var refused: [String] = []
        for _ in 0..<5 {
            let id = queue(f, Self.run(mode: "bogus"))
            f.corveil.onlyAt[id] = "corveil.example"
            refused.append(id)
        }
        f.advance(15)
        await pass(f)
        #expect(refused.allSatisfy { (f.corveil.completions[$0]?["error"] as? String)?.contains("(mode)") == true })

        let secondB = queue(f, Self.run(workspace: "Beta", ticketURL: "https://github.com/beta/app/issues/2"))
        f.corveil.onlyAt[secondB] = "corveil-b.example"
        f.advance(15)
        await pass(f)
        let error = try #require(f.corveil.completions[secondB]?["error"] as? String)
        #expect(error.hasPrefix("refused by this machine (hourly-budget)"))
        #expect(f.recorder.methods() == ["work-on-issue"])
    }

    @Test(arguments: [1, 25])
    func aGatewayWhoseClaimsGetNoAnswerBacksOffAndHoldsUpNoOtherGateway(queued: Int) async throws {
        // Gateway B, polled first, lists `queued` runs but its claims get no
        // answer, each after 15 seconds. Gateway A's run is claimed one
        // timeout into the pass however many B lists, and B is left alone
        // while it backs off.
        let f = try fixture(settings: MachineDispatchSettings(
            enabled: true, workspaces: ["Acme", "Beta"], kinds: [.work], maxConcurrent: 50, perHour: 100))
        addBeta(f)
        f.corveil.claimTimeoutHosts = ["corveil-b.example"]
        let claimedAtA = Box<Date?>(nil)
        let clock = f.clock
        f.corveil.onRequest = { request in
            guard request.url?.path.hasSuffix("/claim") == true else { return }
            if request.url?.host == "corveil-b.example" {
                clock.value = clock.value.addingTimeInterval(15)
            } else if claimedAtA.value == nil {
                claimedAtA.value = clock.value
            }
        }
        for i in 0..<queued {
            let id = queue(f, Self.run(workspace: "Beta", ticketURL: "https://github.com/beta/app/issues/\(i + 1)"))
            f.corveil.onlyAt[id] = "corveil-b.example"
        }
        f.recorder.workSession.value = (UUID(), "acme-1")
        let fromA = queue(f, Self.run())
        f.corveil.onlyAt[fromA] = "corveil.example"
        func toB() -> [URLRequest] { f.corveil.requests.filter { $0.url?.host == "corveil-b.example" } }
        func claimsAtB() -> Int { toB().filter { $0.url?.path.hasSuffix("/claim") == true }.count }

        let start = f.clock.value
        await pass(f)
        #expect(f.corveil.claimed == [fromA])
        #expect(try #require(claimedAtA.value).timeIntervalSince(start) <= 15)
        #expect(claimsAtB() == 1)

        // Backing off: the next pass sends B nothing.
        let sent = toB().count
        f.advance(15)
        await pass(f)
        #expect(toB().count == sent)

        // Once its wait is over, B gets one claim a pass, not one per run.
        f.advance(30)
        await pass(f)
        #expect(claimsAtB() == 2)
    }

    @Test(arguments: [1, 25])
    func aGatewayThatAnswersSlowlyHoldsUpNoOtherGateway(queued: Int) async throws {
        // Gateway B, polled first, answers its run reads only once the test
        // lets it: as slowly as it likes, with `queued` runs. Gateway A's runs
        // are claimed meanwhile, on A's own 15 s schedule, and B isn't polled
        // a second time while its first poll waits.
        let f = try fixture(settings: MachineDispatchSettings(
            enabled: true, workspaces: ["Acme", "Beta"], kinds: [.work], maxConcurrent: 50, perHour: 100))
        addBeta(f)
        let slow = Gate()
        f.corveil.hold = { request in
            request.url?.host == "corveil-b.example" && request.httpMethod == "GET"
                && request.url?.path.hasPrefix("/api/worker-runs/") == true ? slow : nil
        }
        for i in 0..<queued {
            let id = queue(f, Self.run(workspace: "Beta", ticketURL: "https://github.com/beta/app/issues/\(i + 1)"))
            f.corveil.onlyAt[id] = "corveil-b.example"
        }
        f.recorder.workSession.value = (UUID(), "acme")
        let first = queue(f, Self.run(ticketURL: "https://github.com/acme/widgets/issues/1"))
        f.corveil.onlyAt[first] = "corveil.example"
        let pass1 = Task { await f.service.tick(waitForPolls: false) }
        #expect(await eventually { f.corveil.claimed.contains(first) })
        // A's poll is over; B's still waits.
        #expect(await eventually { await f.service.pollsInFlight() == 1 })

        let second = queue(f, Self.run(ticketURL: "https://github.com/acme/widgets/issues/2"))
        f.corveil.onlyAt[second] = "corveil.example"
        f.advance(15)
        let pass2 = Task { await f.service.tick(waitForPolls: false) }
        #expect(await eventually { f.corveil.claimed.contains(second) })
        let toB = f.corveil.requests.filter { $0.url?.host == "corveil-b.example" }
        #expect(toB.filter { $0.url?.path == "/api/worker-runs" }.count == 1)

        // Once B answers, its own runs are claimed. (Released before either
        // pass is awaited: a pass that waited on B would never end otherwise.)
        await slow.release()
        await pass1.value
        await pass2.value
        await f.service.drain()
        let claimsAtB = f.corveil.requests.filter {
            $0.url?.host == "corveil-b.example" && $0.url?.path.hasSuffix("/claim") == true
        }
        #expect(claimsAtB.count == queued)
    }

    @Test func aRunWaitingOnASpentBudgetIsntReadAgainUntilItCouldStart() async throws {
        // One start an hour, spent; five routed runs wait. Each is read once,
        // not again on every poll while the budget stays spent. An hour on,
        // the first is read again and starts, which spends the budget: the
        // other four aren't read.
        let f = try fixture(settings: MachineDispatchSettings(
            enabled: true, workspaces: ["Acme"], kinds: [.work], perHour: 1))
        f.recorder.workSession.value = (UUID(), "first")
        queue(f, Self.run())
        await pass(f)
        let waiting = (2...6).map {
            queue(f, Self.run(routed: true, ticketURL: "https://github.com/acme/widgets/issues/\($0)"))
        }
        func reads() -> Int {
            f.corveil.paths("GET").filter { path in waiting.contains { path == "/api/worker-runs/\($0)" } }.count
        }
        f.advance(15)
        await pass(f)
        #expect(reads() == 5)
        for _ in 0..<3 {
            f.advance(15)
            await pass(f)
        }
        #expect(reads() == 5)

        f.recorder.workSession.value = (UUID(), "later")
        f.advance(3600)
        await pass(f)
        #expect(f.corveil.claimed.intersection(waiting).count == 1)
        #expect(reads() == 6)
    }

    @Test func oneGatewaysRejectedKeyLeavesAnotherGatewaysVaultedKeyAndPollingAlone() async throws {
        // Acme's gateway (A) has a plain key; Beta's (B) an `op://` key, read
        // on the first pass. Then 1Password locks and A's key is revoked: A
        // answers 401. B keeps the key it read, keeps being polled, and its
        // next run is claimed.
        let f = try fixture(settings: MachineDispatchSettings(
            enabled: true, workspaces: ["Acme", "Beta"], kinds: [.work]))
        f.config.value.workspaces.append(WorkspaceInfo(
            name: "Beta", alwaysInclude: ["beta/app"], uploadSessionLogs: true,
            gateway: WorkspaceGateway(baseURL: "https://corveil-b.example",
                                      customHeaders: ["x-citadel-api-key": "op://Private/beta/key"])))
        f.secret.value = Self.keyB
        await pass(f)
        func listingsAtB() -> Int {
            f.corveil.requests.filter { $0.url?.host == "corveil-b.example" && $0.url?.path == "/api/worker-runs" }
                .count
        }
        #expect(listingsAtB() == 1)

        f.secret.value = nil
        f.corveil.rejectedKeys = [Self.key]
        f.advance(15)
        await pass(f)
        #expect(f.logs.value.contains { $0.contains("polling https://corveil.example failed (HTTP 401") })

        f.recorder.workSession.value = (UUID(), "beta-1")
        let fromB = queue(f, Self.run(workspace: "Beta", ticketURL: "https://github.com/beta/app/issues/1"))
        f.corveil.onlyAt[fromB] = "corveil-b.example"
        f.advance(15)
        await pass(f)
        #expect(f.corveil.claimed.contains(fromB))
        #expect(listingsAtB() == 3)
        let status = await f.service.status()
        #expect(status["unresolved_keys"] == .bool(false))
    }

    /// Whether Beta's key is an `op://` reference too, read while Acme's
    /// (which sorts first) waits.
    @Test(arguments: [false, true])
    func aKeyReadThatTakesLongHoldsUpNoGateway(betaVaulted: Bool) async throws {
        // Acme's key is an `op://` reference whose read doesn't return
        // (1Password locked, `op read` waiting out its timeout). Beta's
        // gateway, with a plain key or its own `op://` key, has its run
        // claimed meanwhile, as crowd's loop runs it.
        let f = try fixture(settings: MachineDispatchSettings(
            enabled: true, workspaces: ["Acme", "Beta"], kinds: [.work]))
        addBeta(f)
        for i in f.config.value.workspaces.indices {
            switch f.config.value.workspaces[i].name {
            case "Acme":
                f.config.value.workspaces[i].gateway = WorkspaceGateway(
                    baseURL: Self.base, customHeaders: ["x-citadel-api-key": "op://Private/acme/key"])
            case "Beta" where betaVaulted:
                f.config.value.workspaces[i].gateway = WorkspaceGateway(
                    baseURL: "https://corveil-b.example",
                    customHeaders: ["x-citadel-api-key": "op://Private/beta/key"])
            default:
                break
            }
        }
        f.secrets.value["op://Private/beta/key"] = Self.keyB
        let slowRead = DispatchSemaphore(value: 0)
        f.readHolds.value["op://Private/acme/key"] = slowRead
        f.recorder.workSession.value = (UUID(), "beta-1")
        let fromB = queue(f, Self.run(workspace: "Beta", ticketURL: "https://github.com/beta/app/issues/1"))
        f.corveil.onlyAt[fromB] = "corveil-b.example"
        #expect(await eventually {
            await f.service.tick(waitForPolls: false)
            return f.corveil.claimed.contains(fromB)
        })
        // Released before draining: a drain would wait on the read forever.
        f.readHolds.value = [:]
        slowRead.signal()
        await f.service.drain()
    }

    @Test func aClaimAnsweredBusyBacksTheGatewayOffNotJustTheRun() async throws {
        // 503 says the gateway is down, not that this run can't be claimed:
        // one claim, then the gateway waits out its backoff.
        let f = try fixture()
        let ids = (1...3).map { queue(f, Self.run(ticketURL: "https://github.com/acme/widgets/issues/\($0)")) }
        for id in ids { f.corveil.claimAnswer[id] = (503, #"{"error":{"type":"unavailable","message":"busy"}}"#) }
        await pass(f)
        #expect(f.corveil.claims().count == 1)
        f.advance(15)
        await pass(f)
        #expect(f.corveil.claims().count == 1)
        #expect(f.logs.value.contains { $0.contains("polling https://corveil.example failed (HTTP 503: busy)") })
    }

    @Test func oneOrgsStartingRunsDontHoldBackAnotherOrgs() async throws {
        let f = try fixture(settings: MachineDispatchSettings(
            enabled: true, workspaces: ["Acme", "Beta"], kinds: [.work], maxConcurrent: 1))
        addBeta(f)
        let gate = Gate()
        f.recorder.gate.value = gate
        f.recorder.workSession.value = (UUID(), "s")
        let fromA = queue(f, Self.run(ticketURL: "https://github.com/acme/widgets/issues/1"))
        f.corveil.onlyAt[fromA] = "corveil.example"
        await f.service.tick()
        #expect(f.corveil.claimed == [fromA])

        // A's run is still starting: A's next waits, B's starts.
        let secondA = queue(f, Self.run(ticketURL: "https://github.com/acme/widgets/issues/2"))
        f.corveil.onlyAt[secondA] = "corveil.example"
        let fromB = queue(f, Self.run(workspace: "Beta", ticketURL: "https://github.com/beta/app/issues/1"))
        f.corveil.onlyAt[fromB] = "corveil-b.example"
        f.advance(15)
        await f.service.tick()
        #expect(f.corveil.claimed == [fromA, fromB])
        #expect(f.corveil.completions[secondA] == nil)
        #expect(f.logs.value.contains { $0.contains("run \(secondA) waits (concurrency)") })
        await gate.release()
        await f.service.drain()
    }

    @Test func aRunOnlyStartsInAWorkspaceTheGatewayItWasQueuedOnServes() async throws {
        // Acme is on gateway A, Beta on gateway B: another org's gateway and
        // key. A run queued on A that names Beta must not start a session on
        // B, nor report B's session back to A.
        let f = try fixture(settings: MachineDispatchSettings(
            enabled: true, workspaces: ["Acme", "Beta"], kinds: [.work, .manager]))
        let gatewayB = WorkspaceGateway(
            baseURL: "https://corveil-b.example", customHeaders: ["x-citadel-api-key": "Bearer \(Self.keyB)"])
        f.config.value.workspaces.append(WorkspaceInfo(
            name: "Beta", alwaysInclude: ["beta/app"], uploadSessionLogs: true, gateway: gatewayB))
        f.recorder.workSession.value = (UUID(), "beta-session")
        let pinned = queue(f, Self.run(workspace: "Beta", ticketURL: "https://github.com/beta/app/issues/3"))
        let routed = queue(f, Self.run(routed: true, workspace: "Beta", mode: "manager", ticketURL: nil,
                                       prompt: "Say hello."))
        f.corveil.onlyAt[pinned] = "corveil.example"
        f.corveil.onlyAt[routed] = "corveil.example"
        await pass(f)
        #expect(f.recorder.calls.value.isEmpty)
        let error = f.corveil.completions[pinned]?["error"] as? String
        #expect(error?.hasPrefix("refused by this machine (workspace)") == true)
        #expect(error?.contains("isn't served by the Corveil gateway this run was queued on") == true)
        #expect(f.corveil.completions[pinned]?["output"] == nil)
        let completedAt = f.corveil.requests.filter { $0.url?.path.hasSuffix("/\(pinned)/complete") == true }
        #expect(completedAt.map { $0.url?.host } == ["corveil.example"])
        // Routed by workspace: left for a machine that gets it from B.
        #expect(!f.corveil.claimed.contains(routed))
        #expect(f.corveil.completions[routed] == nil)

        // Queued on B, where Beta lives, the same request starts.
        let fromB = queue(f, Self.run(workspace: "Beta", ticketURL: "https://github.com/beta/app/issues/4"))
        f.corveil.onlyAt[fromB] = "corveil-b.example"
        f.advance(15)
        await pass(f)
        #expect(f.recorder.methods() == ["work-on-issue"])
        #expect(f.corveil.claimed.contains(fromB))
        #expect(f.corveil.completions[fromB]?["error"] == nil)
    }

    static let keyC = "sk-citadel-TESTTESTTEST-C"

    /// The key a run was claimed with.
    func claimKey(_ f: Fixture, _ id: String) -> String? {
        f.corveil.requests.first { $0.url?.path == "/api/worker-runs/\(id)/claim" }?
            .value(forHTTPHeaderField: "Authorization")?.replacingOccurrences(of: "Bearer ", with: "")
    }

    /// `Other` on Acme's Corveil with its own key: one of Acme's org
    /// (`sameOrg`), where Corveil lists each run under both keys, or
    /// another org's, where a run queued in Acme's org is listed under
    /// Acme's key only. Destinations are polled in key-hash order, so
    /// whichever key comes first must not fail the other's run.
    @Test(arguments: [true, false])
    func aPinnedRunStartsWithTheKeyThatServesItsWorkspace(sameOrg: Bool) async throws {
        let f = try fixture(settings: MachineDispatchSettings(
            enabled: true, workspaces: ["Acme", "Other"], kinds: [.manager]))
        f.config.value.workspaces[1].gateway = WorkspaceGateway(
            baseURL: Self.base, customHeaders: ["x-citadel-api-key": "Bearer \(Self.keyC)"])
        if !sameOrg { f.corveil.orgByKey[Self.keyC] = "org-2" }
        f.recorder.results.value["create-manager"] = ["session_id": .string(UUID().uuidString), "name": .string("m")]
        let forAcme = queue(f, Self.run(mode: "manager", ticketURL: nil, prompt: "Say hello."))
        let forOther = queue(f, Self.run(workspace: "Other", mode: "manager", ticketURL: nil, prompt: "Say hello."))
        if !sameOrg {
            f.corveil.onlyKey[forAcme] = Self.key
            f.corveil.onlyKey[forOther] = Self.key
        }
        // Two polls: until a key's whoami has answered, its org isn't
        // known, and a run it might serve is left for it, not failed.
        await pass(f)
        f.advance(15)
        await pass(f)

        let acme = try #require(f.corveil.completions[forAcme])
        #expect(acme["error"] == nil)
        #expect(claimKey(f, forAcme) == Self.key)
        if sameOrg {
            let other = try #require(f.corveil.completions[forOther])
            #expect(other["error"] == nil)
            #expect(claimKey(f, forOther) == Self.keyC)
            #expect(f.recorder.methods() == ["create-manager", "create-manager"])
            #expect(f.logs.value.contains {
                $0.contains("is for workspace Other, which another key on this Corveil serves here")
                    || $0.contains("is for workspace Acme, which another key on this Corveil serves here")
            })
        } else {
            // Queued in Acme's org for another org's workspace: still refused.
            let error = try #require(f.corveil.completions[forOther]?["error"] as? String)
            #expect(error.hasPrefix("refused by this machine (workspace)"))
            #expect(claimKey(f, forOther) == Self.key)
            #expect(f.recorder.methods() == ["create-manager"])
        }
    }

    /// `Other`'s key is an `op://` reference on Acme's Corveil that doesn't
    /// resolve yet (1Password locked): which org it is in isn't known, as
    /// with a `whoami` that hasn't answered. Once it resolves, Other's own
    /// key takes a run of its org, and one queued in another org is refused.
    @Test(arguments: [true, false])
    func aPinnedRunForAWorkspaceWhoseKeyIsntReadYetStaysQueued(sameOrg: Bool) async throws {
        let f = try fixture(settings: MachineDispatchSettings(
            enabled: true, workspaces: ["Acme", "Other"], kinds: [.manager]))
        f.config.value.workspaces[1].gateway = WorkspaceGateway(
            baseURL: Self.base, customHeaders: ["x-citadel-api-key": "op://Private/corveil/key"])
        f.recorder.results.value["create-manager"] = ["session_id": .string(UUID().uuidString), "name": .string("m")]
        let id = queue(f, Self.run(workspace: "Other", mode: "manager", ticketURL: nil, prompt: "Say hello."))
        if !sameOrg {
            f.corveil.onlyKey[id] = Self.key  // queued in Acme's org
            f.corveil.orgByKey[Self.keyC] = "org-2"
        }
        await pass(f)
        f.advance(15)
        await pass(f)
        // Acme's key lists it but doesn't serve Other: left, not failed.
        #expect(f.corveil.claims().isEmpty)
        #expect(f.corveil.completions[id] == nil)
        #expect(f.logs.value.contains {
            $0.contains("run \(id) is for workspace Other, which another key on this Corveil serves here")
        })

        // 1Password unlocks; the key is read again on the heartbeat's retry.
        f.secret.value = Self.keyC
        f.advance(MachineHeartbeatService.unresolvedRetry)
        await pass(f)
        f.advance(15)
        await pass(f)
        if sameOrg {
            #expect(f.recorder.methods() == ["create-manager"])
            #expect(claimKey(f, id) == Self.keyC)
            #expect(f.corveil.completions[id]?["error"] == nil)
        } else {
            let error = try #require(f.corveil.completions[id]?["error"] as? String)
            #expect(error.hasPrefix("refused by this machine (workspace)"))
            #expect(claimKey(f, id) == Self.key)
            #expect(f.recorder.calls.value.isEmpty)
        }
    }

    @Test func aRunWhoseRepoAnotherOrgsWorkspaceOwnsIsRefused() async throws {
        // Acme (gateway A) takes acme/* by glob; Beta (gateway B, another
        // org's) names acme/api exactly, so a session on acme/api opens in
        // Beta, on B's gateway: work-on-issue and start-review take no
        // workspace and find it again from the repo. A run queued on A for
        // Acme naming acme/api passes the gateway check for Acme and Acme's
        // glob tracks it, but it must not start.
        let f = try fixture(settings: MachineDispatchSettings(
            enabled: true, workspaces: ["Acme", "Beta"], kinds: [.work, .review]))
        f.config.value.workspaces[0].alwaysInclude = ["acme/*"]
        let gatewayB = WorkspaceGateway(
            baseURL: "https://corveil-b.example", customHeaders: ["x-citadel-api-key": "Bearer \(Self.keyB)"])
        f.config.value.workspaces.append(WorkspaceInfo(
            name: "Beta", alwaysInclude: ["acme/api"], uploadSessionLogs: true, gateway: gatewayB))
        let review = queue(f, Self.run(mode: "review", ticketURL: nil, prURL: "https://github.com/acme/api/pull/3"))
        let work = queue(f, Self.run(ticketURL: "https://github.com/acme/api/issues/4"))
        f.corveil.onlyAt[review] = "corveil.example"
        f.corveil.onlyAt[work] = "corveil.example"
        await pass(f)
        #expect(f.recorder.calls.value.isEmpty)
        for id in [review, work] {
            let error = f.corveil.completions[id]?["error"] as? String
            #expect(error?.hasPrefix("refused by this machine (url)") == true, "\(id)")
            #expect(error?.contains("opens in another workspace on this machine") == true, "\(id)")
            // The other org's workspace isn't named to this one.
            #expect(error?.contains("Beta") == false, "\(id)")
        }

        // A repo Acme owns still starts, and its session is looked for in Acme.
        let fine = queue(f, Self.run(ticketURL: "https://github.com/acme/widgets/issues/5"))
        f.corveil.onlyAt[fine] = "corveil.example"
        f.recorder.workSession.value = (UUID(), "acme-session")
        f.advance(15)
        await pass(f)
        #expect(f.recorder.methods() == ["work-on-issue"])
        #expect(f.recorder.askedWorkspaces.value == ["Acme"])
        #expect(f.corveil.completions[fine]?["error"] == nil)
    }

    @Test func aRepoTwoWorkspacesMatchByGlobOpensInTheEarlierOne() throws {
        // Both glob acme/*: the one earlier in the config owns acme/api.
        let a = WorkspaceGateway(baseURL: Self.base, customHeaders: ["x-citadel-api-key": "Bearer \(Self.key)"])
        let b = WorkspaceGateway(
            baseURL: "https://corveil-b.example", customHeaders: ["x-citadel-api-key": "Bearer \(Self.keyB)"])
        let acme = WorkspaceInfo(name: "Acme", alwaysInclude: ["acme/*"], uploadSessionLogs: true, gateway: a)
        let beta = WorkspaceInfo(name: "Beta", alwaysInclude: ["acme/*"], uploadSessionLogs: true, gateway: b)
        var config = AppConfig()
        config.workspaces = [beta, acme]
        let pr = "https://github.com/acme/api/pull/3"
        guard case .failure(let problem) = MachineDispatchPolicy.trackedURL(
            pr, kind: .pullRequest, workspace: "Acme", config: config) else {
            Issue.record("Beta comes first, so acme/api isn't Acme's")
            return
        }
        #expect(problem.message.contains("opens in another workspace on this machine"))
        config.workspaces = [acme, beta]
        #expect(MachineDispatchPolicy.trackedURL(pr, kind: .pullRequest, workspace: "Acme", config: config)
            == .success("https://github.com/acme/api/pull/3"))
    }

    @Test func aWorkSessionCountsOnlyInTheRunsWorkspaceFolder() {
        let devRoot = "/dev-root"
        let url = "https://github.com/acme/widgets/issues/7"
        func session(_ name: String, after seconds: TimeInterval) -> Session {
            Session(id: UUID(), name: name, kind: .work, ticketURL: url, createdAt: Self.t0.addingTimeInterval(seconds))
        }
        func tree(_ s: Session, in folder: String) -> SessionWorktree {
            SessionWorktree(
                sessionID: s.id, repoName: "widgets", repoPath: "\(devRoot)/\(folder)/widgets",
                worktreePath: "\(devRoot)/\(folder)/widgets-7-fix", branch: "feature/7", isPrimary: true)
        }
        let here = session("acme", after: 5)
        let elsewhere = session("beta", after: 10)  // newer, but another workspace's
        let bare = session("bare", after: 20)       // no worktree registered yet
        let worktrees = [here.id: [tree(here, in: "acme")], elsewhere.id: [tree(elsewhere, in: "Beta")]]
        let found = MachineDispatchService.workSession(
            for: url, since: Self.t0, workspace: "Acme", devRoot: devRoot, in: [here, elsewhere, bare],
            worktrees: worktrees)
        #expect(found?.id == here.id)
        #expect(MachineDispatchService.workSession(
            for: url, since: Self.t0, workspace: "Acme", devRoot: devRoot, in: [elsewhere, bare],
            worktrees: worktrees) == nil)
    }

    // MARK: - Approval

    @Test func aRunFromAnotherSourceWaitsForApprovalThenStarts() async throws {
        let f = try fixture()
        let session = UUID()
        f.recorder.workSession.value = (session, "approved")
        let id = queue(f, Self.run(source: "decision"))
        await pass(f)
        #expect(f.corveil.claims().isEmpty)
        let status = await f.service.status()
        guard case .array(let pending)? = status["pending_approvals"], case .object(let card)? = pending.first else {
            Issue.record("no pending approval")
            return
        }
        #expect(card["run_id"] == .string(id))
        #expect(card["requested_by"] == .string(Self.user))
        #expect(card["source"] == .string("decision"))
        #expect(card["url"] == .string("https://github.com/acme/widgets/issues/7"))

        // A later poll holds it, and logs nothing more.
        f.advance(15)
        await pass(f)
        #expect(f.corveil.claims().isEmpty)

        let answer = try await f.service.approve(runID: id)
        #expect(answer["status"] == .string("starting"))
        await f.service.drain()
        #expect(f.recorder.methods() == ["work-on-issue"])
        #expect((f.corveil.completions[id]?["output"] as? [String: String])?["session_id"] == session.uuidString)
        #expect(DispatchLedger(url: f.ledgerURL).entry(id)?.approvedBy == "operator")
        #expect(f.logs.value.contains("[dispatch] operator approved run \(id)"))
    }

    @Test func requireApprovalHoldsEvenTheOwnersOwnRuns() async throws {
        let f = try fixture(settings: MachineDispatchSettings(
            enabled: true, workspaces: ["Acme"], kinds: [.work], requireApproval: true))
        queue(f, Self.run(source: "interactive"))
        await pass(f)
        #expect(f.corveil.claims().isEmpty)
        let status = await f.service.status()
        if case .array(let pending)? = status["pending_approvals"] { #expect(pending.count == 1) } else {
            Issue.record("no pending approvals")
        }
    }

    @Test func declineFailsTheRunWithTheOperatorsReason() async throws {
        let f = try fixture()
        let id = queue(f, Self.run(mode: "manager", ticketURL: nil, prompt: "do it", source: "decision"))
        await pass(f)
        _ = try await f.service.decline(runID: id)
        #expect(f.recorder.calls.value.isEmpty)
        #expect(f.corveil.completions[id]?["error"] as? String == "declined by the operator")
        #expect(DispatchLedger(url: f.ledgerURL).entry(id)?.state == .declined)
        await #expect(throws: MachineDispatchService.ApprovalError.self) {
            _ = try await f.service.approve(runID: id)
        }
    }

    @Test(arguments: ["disabled", "machines.dispatch", "machines.identity"])
    func approveFailsClosedOnceDispatchIsOff(_ what: String) async throws {
        let f = try fixture()
        let id = queue(f, Self.run(source: "decision"))
        await pass(f)
        switch what {
        case "disabled":
            try f.identity.setDispatch(MachineDispatchSettings(enabled: false, workspaces: ["Acme"], kinds: [.work]))
        case "machines.dispatch":
            ExperimentFlags.turnOff(.machinesDispatch, in: &f.config.value)
        default:
            ExperimentFlags.turnOff(.machinesIdentity, in: &f.config.value)
        }
        // The card is still up: the next poll hasn't cleared it yet.
        await #expect(throws: MachineDispatchService.ApprovalError.self) {
            _ = try await f.service.approve(runID: id)
        }
        #expect(f.corveil.claims().isEmpty)
        #expect(f.recorder.calls.value.isEmpty)
    }

    @Test func approveWhileTheKeysOwnerIsUnknownSaysSoAndKeepsTheCard() async throws {
        // The card is up; then the gateway answers 401, which forgets whose
        // key it is. Approve says why it can't start the run, not that
        // someone else sent it, and claims nothing. Once the key works
        // again, the next poll has the owner and Approve starts it.
        let f = try fixture()
        f.recorder.workSession.value = (UUID(), "s")
        let id = queue(f, Self.run(source: "decision"))
        await pass(f)
        f.corveil.rejectedKeys = [Self.key]
        f.advance(15)
        await pass(f)
        await #expect {
            _ = try await f.service.approve(runID: id)
        } throws: { error in
            let message = (error as? MachineDispatchService.ApprovalError)?.message ?? ""
            return message.contains(MachineDispatchPolicy.ownerUnknownReason) && !message.contains("someone other")
        }
        #expect(f.corveil.claims().isEmpty)
        #expect(f.corveil.completions[id] == nil)

        f.corveil.rejectedKeys = []
        f.advance(MachineDispatchService.maxBackoff)
        await pass(f)
        _ = try await f.service.approve(runID: id)
        await f.service.drain()
        #expect(f.corveil.claimed.contains(id))
        #expect(f.recorder.methods() == ["work-on-issue"])
    }

    @Test func approvingARunThatLeftTheQueueIsRefused() async throws {
        let f = try fixture()
        let id = queue(f, Self.run(source: "decision"))
        await pass(f)
        f.corveil.runs[id] = nil  // expired or withdrawn
        f.advance(15)
        await pass(f)
        await #expect(throws: MachineDispatchService.ApprovalError.self) {
            _ = try await f.service.approve(runID: id)
        }
        #expect(f.corveil.claims().isEmpty)
    }

    /// Where Acme's gateway moves while its run's card is up.
    enum Move: String, CaseIterable, Sendable {
        /// A key of another org on the same Corveil, whose `whoami` hasn't
        /// answered when Approve is pressed.
        case anotherOrgsKey
        /// Another Corveil, before the next poll.
        case anotherCorveil
        /// Another key of the run's own org on the same Corveil.
        case sameOrgsOtherKey
    }

    @Test(arguments: Move.allCases)
    func approveStartsNothingOnceTheWorkspaceMovedToAnotherGateway(_ move: Move) async throws {
        let f = try fixture(settings: MachineDispatchSettings(
            enabled: true, workspaces: ["Acme", "Other"], kinds: [.manager], requireApproval: true))
        f.recorder.results.value["create-manager"] = ["session_id": .string(UUID().uuidString), "name": .string("m")]
        let id = queue(f, Self.run(mode: "manager", ticketURL: nil, prompt: "Say hello."))
        switch move {
        case .anotherOrgsKey:
            f.corveil.onlyKey[id] = Self.key  // queued in org 1
            f.corveil.orgByKey[Self.keyC] = "org-2"
        case .anotherCorveil:
            f.corveil.onlyAt[id] = "corveil.example"
        case .sameOrgsOtherKey:
            break  // org 1's runs are listed under both keys
        }
        await pass(f)
        #expect(f.corveil.claims().isEmpty)

        // Acme moves; Other stays on the key that listed the run, so that
        // destination and its card are still there.
        f.config.value.workspaces[0].gateway = move == .anotherCorveil
            ? WorkspaceGateway(baseURL: "https://corveil-b.example",
                               customHeaders: ["x-citadel-api-key": "Bearer \(Self.keyB)"])
            : WorkspaceGateway(baseURL: Self.base, customHeaders: ["x-citadel-api-key": "Bearer \(Self.keyC)"])
        do {
            _ = try await f.service.approve(runID: id)
            Issue.record("approve started run \(id) through a gateway that no longer serves Acme")
        } catch let error as MachineDispatchService.ApprovalError {
            #expect(error.message == "run \(id) wasn't started: its workspace isn't served by the Corveil gateway "
                + "it was queued on any more")
        }
        await f.service.drain()
        #expect(f.corveil.claims().isEmpty)
        #expect(f.recorder.calls.value.isEmpty)
        let cards = await f.service.status()["pending_approvals"]
        #expect(cards == .array([]))

        // The next polls decide again, as for a run never shown.
        f.advance(15)
        await pass(f)
        f.advance(15)
        await pass(f)
        switch move {
        case .anotherOrgsKey, .anotherCorveil:
            // Org 1's run for a workspace now on another org's gateway.
            let error = try #require(f.corveil.completions[id]?["error"] as? String)
            #expect(error.hasPrefix("refused by this machine (workspace)"))
            #expect(claimKey(f, id) == Self.key)
            #expect(f.recorder.calls.value.isEmpty)
        case .sameOrgsOtherKey:
            // The key that serves Acme now puts the card back up, and it starts.
            #expect(f.corveil.claims().isEmpty)
            _ = try await f.service.approve(runID: id)
            await f.service.drain()
            #expect(f.recorder.methods() == ["create-manager"])
            #expect(claimKey(f, id) == Self.keyC)
            #expect(f.corveil.completions[id]?["error"] == nil)
        }
    }

    // MARK: - A change while a poll waits on Corveil

    /// The gateway `move` sends Acme to.
    static func gateway(_ move: Move) -> WorkspaceGateway {
        move == .anotherCorveil
            ? WorkspaceGateway(baseURL: "https://corveil-b.example",
                               customHeaders: ["x-citadel-api-key": "Bearer \(keyB)"])
            : WorkspaceGateway(baseURL: base, customHeaders: ["x-citadel-api-key": "Bearer \(keyC)"])
    }

    @Test(arguments: Move.allCases)
    func aPollStartsNothingThroughAGatewayTheWorkspaceLeftWhileItWaited(_ move: Move) async throws {
        let f = try fixture(settings: MachineDispatchSettings(
            enabled: true, workspaces: ["Acme", "Other"], kinds: [.manager]))
        f.recorder.results.value["create-manager"] = ["session_id": .string(UUID().uuidString), "name": .string("m")]
        let id = queue(f, Self.run(mode: "manager", ticketURL: nil, prompt: "Say hello."))
        switch move {
        case .anotherOrgsKey:
            f.corveil.onlyKey[id] = Self.key  // queued in org 1
            f.corveil.orgByKey[Self.keyC] = "org-2"
        case .anotherCorveil:
            f.corveil.onlyAt[id] = "corveil.example"
        case .sameOrgsOtherKey:
            break  // org 1's runs are listed under both keys
        }
        // Acme moves while the poll reads the run, after the listing; Other
        // stays on the key that listed it.
        let config = f.config
        let moved = Self.gateway(move)
        f.corveil.onRequest = { request in
            if request.httpMethod == "GET", request.url?.path == "/api/worker-runs/\(id)" {
                config.value.workspaces[0].gateway = moved
            }
        }
        await pass(f)
        // Nothing starts through the key that no longer serves Acme.
        #expect(f.recorder.calls.value.isEmpty)
        #expect(f.corveil.claims().isEmpty || f.corveil.completions[id]?["error"] != nil)

        // Later polls decide as for any run.
        f.advance(15)
        await pass(f)
        f.advance(15)
        await pass(f)
        switch move {
        case .anotherOrgsKey, .anotherCorveil:
            let error = try #require(f.corveil.completions[id]?["error"] as? String)
            #expect(error.hasPrefix("refused by this machine (workspace)"))
            #expect(claimKey(f, id) == Self.key)
            #expect(f.recorder.calls.value.isEmpty)
        case .sameOrgsOtherKey:
            #expect(f.recorder.methods() == ["create-manager"])
            #expect(claimKey(f, id) == Self.keyC)
            #expect(f.corveil.completions[id]?["error"] == nil)
        }
    }

    @Test func aRunReadWhileDispatchWasTurnedOffAndOnAgainIsNeitherStartedNorFailed() async throws {
        // As crowd's loop runs it: the owner's run, pinned here, is being
        // read when dispatch is turned off, a pass runs, and it's turned on
        // again. The poll goes on with a destination whose `whoami` hasn't
        // answered: the run isn't claimed and failed as someone else's, and
        // the next poll starts it.
        let f = try fixture()
        f.recorder.workSession.value = (UUID(), "s")
        let id = queue(f, Self.run())
        let slow = Gate()
        let reading = Box(false)
        f.corveil.hold = { request in
            guard request.httpMethod == "GET", request.url?.path.hasSuffix(id) == true else { return nil }
            reading.value = true
            return slow
        }
        let first = Task { await f.service.tick(waitForPolls: false) }
        #expect(await eventually { reading.value })
        let settings = try #require(f.identity.current().dispatch)
        try f.identity.setDispatch(MachineDispatchSettings(enabled: false, workspaces: ["Acme"], kinds: [.work]))
        await f.service.tick(waitForPolls: false)
        try f.identity.setDispatch(settings)
        await f.service.tick(waitForPolls: false)
        f.corveil.hold = nil
        await slow.release()
        await first.value
        await f.service.drain()
        #expect(f.corveil.claims().isEmpty)
        #expect(f.corveil.completions[id] == nil)
        #expect(DispatchLedger(url: f.ledgerURL).entry(id) == nil)
        #expect(!f.logs.value.contains { $0.contains("(requester)") })

        f.advance(15)
        await pass(f)
        #expect(f.corveil.claimed.contains(id))
        #expect(f.recorder.methods() == ["work-on-issue"])
        #expect(f.corveil.completions[id]?["error"] == nil)
    }

    @Test(arguments: ["disabled", "machines.dispatch", "machines.identity"])
    func aPollStartsNothingOnceDispatchWasTurnedOffWhileItWaited(_ what: String) async throws {
        let f = try fixture()
        f.recorder.workSession.value = (UUID(), "s")
        let id = queue(f, Self.run())
        let pinnedAndRefused = queue(f, Self.run(mode: "review", ticketURL: nil,
                                                 prURL: "https://github.com/acme/widgets/pull/9", agent: "codex"))
        let identity = f.identity, config = f.config
        f.corveil.onRequest = { request in
            guard request.httpMethod == "GET", request.url?.path.hasPrefix("/api/worker-runs/") == true else { return }
            switch what {
            case "disabled":
                try? identity.setDispatch(MachineDispatchSettings(enabled: false, workspaces: ["Acme"], kinds: [.work]))
            case "machines.dispatch":
                ExperimentFlags.turnOff(.machinesDispatch, in: &config.value)
            default:
                ExperimentFlags.turnOff(.machinesIdentity, in: &config.value)
            }
        }
        await pass(f)
        // Neither the run that would start nor the one that would be
        // refused is claimed: this machine stopped taking dispatched runs.
        // Nor is the second read: the poll stops once dispatch is off.
        #expect(f.corveil.paths("GET").filter { $0.hasPrefix("/api/worker-runs/") }.count == 1)
        #expect(f.corveil.claims().isEmpty)
        #expect(f.recorder.calls.value.isEmpty)
        #expect(DispatchLedger(url: f.ledgerURL).entry(id) == nil)
        #expect(DispatchLedger(url: f.ledgerURL).entry(pinnedAndRefused) == nil)
    }

    // MARK: - A claim Corveil refuses

    @Test func aRefusedClaimIsTriedAgainLessOftenAndItsAnswerLoggedOnce() async throws {
        let f = try fixture()
        f.recorder.workSession.value = (UUID(), "s")
        let id = queue(f, Self.run())
        f.corveil.claimAnswer[id] = (403, #"{"error":{"type":"not_your_machine","message":"not yours"}}"#)
        func lines() -> Int { f.logs.value.filter { $0.contains("couldn't claim run \(id)") }.count }

        // Twenty polls in the first five minutes: one claim, one line.
        for _ in 0..<20 {
            await pass(f)
            f.advance(15)
        }
        #expect(f.corveil.claims().count == 1)
        #expect(lines() == 1)
        #expect(f.logs.value.contains { $0.contains("the poll tries again in 5 minutes, then less often") })

        // Five minutes on: tried again, and the same answer isn't logged again.
        await pass(f)
        #expect(f.corveil.claims().count == 2)
        #expect(lines() == 1)

        // Then ten minutes.
        for _ in 0..<39 {
            f.advance(15)
            await pass(f)
        }
        #expect(f.corveil.claims().count == 2)
        f.advance(15)
        await pass(f)
        #expect(f.corveil.claims().count == 3)
        #expect(lines() == 1)
        #expect(f.recorder.calls.value.isEmpty)

        // Once Corveil takes the claim, the run starts.
        f.corveil.claimAnswer[id] = nil
        f.advance(20 * 60)
        await pass(f)
        #expect(f.corveil.claims().count == 4)
        #expect(f.recorder.methods() == ["work-on-issue"])
    }

    @Test func listsOnlyTheWorkspacesTheHeartbeatNames() async throws {
        // Corveil checks a claim against the last heartbeat, which names at
        // most 64 workspaces: a run listed for a 65th would be refused at
        // every claim.
        let names = ["Acme", "Other"] + (0..<68).map { String(format: "W%02d", $0) }
        let f = try fixture(settings: MachineDispatchSettings(enabled: true, workspaces: names, kinds: [.work]))
        let gateway = f.config.value.workspaces[0].gateway
        for name in names.dropFirst(2) {
            f.config.value.workspaces.append(WorkspaceInfo(
                name: name, alwaysInclude: [], uploadSessionLogs: true, gateway: gateway))
        }
        await pass(f)
        let list = try #require(f.corveil.requests.first { $0.url?.path == "/api/worker-runs" })
        let query = try #require(list.url.flatMap { URLComponents(url: $0, resolvingAgainstBaseURL: false) })
        let caps = try #require(query.queryItems?.first { $0.name == "caps" }?.value).split(separator: ",")
        let ws = caps.filter { $0.hasPrefix("ws:") }.map { String($0.dropFirst(3)) }
        #expect(ws == MachineHeartbeat.advertised(workspaces: names))
        #expect(ws.count == MachineHeartbeat.maxWorkspaces)
        #expect(ws.last == "W61")
    }

    @Test func corveilJSONKeepsBoolsApartFromNumbersOnEveryPlatform() throws {
        let text = #"{"on":true,"off":false,"one":1,"half":1.5,"name":"mini","none":null,"list":[false,2]}"#
        let any = try JSONSerialization.jsonObject(with: Data(text.utf8))
        #expect(dispatchJSONValue(any) == .object([
            "on": .bool(true), "off": .bool(false), "one": .int(1), "half": .double(1.5),
            "name": .string("mini"), "none": .null, "list": .array([.bool(false), .int(2)]),
        ]))
        #expect(dispatchJSONValue("plain") == .string("plain"))
        #expect(dispatchJSONValue(NSNumber(value: true)) == .bool(true))
        #expect(dispatchJSONValue(NSNumber(value: 0)) == .int(0))
    }

    // MARK: - The ledger file

    static func ledgerEntry(_ id: String = UUID().uuidString.lowercased()) -> DispatchLedgerEntry {
        DispatchLedgerEntry(
            runID: id, state: .starting, mode: "work", workspace: "Acme", url: nil, requestedBy: user,
            source: "interactive", destinationID: "d", claimedAt: t0)
    }

    static func ledgerDirectory() throws -> URL {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("dispatch-ledger-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    @Test func theLedgerIsWrittenOwnerOnlyWithNoTempFileLeft() throws {
        let dir = try Self.ledgerDirectory()
        let url = dir.appendingPathComponent(DispatchLedger.fileName)
        let ledger = DispatchLedger(url: url, log: { _ in })
        try ledger.upsert(Self.ledgerEntry())
        try ledger.upsert(Self.ledgerEntry())
        let mode = try FileManager.default.attributesOfItem(atPath: url.path)[.posixPermissions] as? NSNumber
        #expect(mode?.intValue == 0o600)
        #expect(try FileManager.default.contentsOfDirectory(atPath: dir.path) == [DispatchLedger.fileName])
        #expect(DispatchLedger(url: url, log: { _ in }).entries().count == 2)
    }

    @Test func aRunTheLedgerCouldntWriteStillCountsTowardTheCaps() throws {
        // The ledger's folder is a plain file, so every write fails.
        let dir = try Self.ledgerDirectory()
        let blocker = dir.appendingPathComponent("not-a-folder")
        try Data().write(to: blocker)
        let ledger = DispatchLedger(url: blocker.appendingPathComponent(DispatchLedger.fileName), log: { _ in })
        var entry = Self.ledgerEntry()
        #expect(throws: (any Error).self) { try ledger.upsert(entry) }
        // Still counted: the budget and the redelivery check see it.
        #expect(ledger.entry(entry.runID) == entry)
        #expect(ledger.budgetCount(since: Self.t0, destinationID: "d") == 1)
        #expect(ledger.budgetCount(since: Self.t0, destinationID: "other") == 0)
        entry.state = .started
        entry.startedAt = Self.t0
        #expect(throws: (any Error).self) { try ledger.upsert(entry) }
        #expect(ledger.entries() == [entry])
        #expect(ledger.budgetCount(since: Self.t0, destinationID: "d") == 1)
    }

    @Test func aStartFromTheLastHourOutlastsTheTrimHoweverManyRunsFinishAfterIt() throws {
        // Ten refusals on gateway A after one start on gateway B, with room
        // for three finished entries: B's start still counts toward its own
        // budget, and the file stays bounded.
        let dir = try Self.ledgerDirectory()
        let ledger = DispatchLedger(url: dir.appendingPathComponent(DispatchLedger.fileName), keep: 3, log: { _ in })
        var start = Self.ledgerEntry()
        start.destinationID = "b"
        start.state = .completed
        start.startedAt = Self.t0
        start.finishedAt = Self.t0
        try ledger.upsert(start, now: Self.t0)
        for i in 1...10 {
            var refused = Self.ledgerEntry()
            refused.destinationID = "a"
            refused.state = .refused
            refused.finishedAt = Self.t0.addingTimeInterval(TimeInterval(i))
            try ledger.upsert(refused, now: Self.t0.addingTimeInterval(TimeInterval(i)))
        }
        #expect(ledger.budgetCount(since: Self.t0.addingTimeInterval(-60), destinationID: "b") == 1)
        #expect(ledger.entries().count == 4)
        #expect(ledger.entries().filter { $0.destinationID == "a" }.count == 3)

        // Out of the window, the start drops at the next write like any other.
        var later = Self.ledgerEntry()
        later.state = .refused
        try ledger.upsert(later, now: Self.t0.addingTimeInterval(DispatchLedger.budgetWindow + 1))
        #expect(ledger.entry(start.runID) == nil)
        #expect(ledger.entries().count == 3)
    }

    @Test func aLedgerThatCantBeReadIsLoggedAndKeptAside() throws {
        let dir = try Self.ledgerDirectory()
        let url = dir.appendingPathComponent(DispatchLedger.fileName)
        try Data("not json".utf8).write(to: url)
        let logs = Box<[String]>([])
        let ledger = DispatchLedger(url: url, log: { logs.value.append($0) })
        #expect(ledger.entries().isEmpty)
        #expect(logs.value.count == 1)
        #expect(logs.value.first?.contains("couldn't be read") == true)
        #expect(logs.value.first?.contains("dispatch budget starts over") == true)
        #expect(logs.value.first?.contains(ledger.corruptURL.lastPathComponent) == true)
        #expect(try String(contentsOf: ledger.corruptURL, encoding: .utf8) == "not json")
        #expect(!FileManager.default.fileExists(atPath: url.path))
        // It carries on with a new file, and says so only once.
        let id = UUID().uuidString.lowercased()
        try ledger.upsert(Self.ledgerEntry(id))
        #expect(ledger.entries().count == 1)
        #expect(logs.value.count == 1)
        #expect(DispatchLedger(url: url, log: { _ in }).entry(id) != nil)
    }

    // MARK: - Idempotency and completion

    @Test func aRedeliveredRunDoesntStartTwice() async throws {
        let f = try fixture()
        f.recorder.workSession.value = (UUID(), "once")
        let id = queue(f, Self.run())
        await pass(f)
        #expect(f.recorder.methods() == ["work-on-issue"])

        // Corveil lists it again (a retry on its side): nothing new happens.
        f.corveil.claimed.remove(id)
        f.advance(15)
        await pass(f)
        // And after a restart, from the ledger on disk.
        let again = f.restarted()
        await again.tick()
        await again.drain()
        #expect(f.recorder.methods() == ["work-on-issue"])
        #expect(f.corveil.claims().count == 1)
    }

    @Test func aWorkSessionThatNeverAppearsFailsAfterFifteenMinutes() async throws {
        let f = try fixture()
        let id = queue(f, Self.run())
        await pass(f)
        let error = try #require(f.corveil.completions[id]?["error"] as? String)
        #expect(error == "the session didn't appear within 15 minutes")
        // On the injected clock: 15 minutes of 5 s looks, and no more.
        #expect(f.clock.value.timeIntervalSince(Self.t0) >= 15 * 60)
        #expect(f.clock.value.timeIntervalSince(Self.t0) < 15 * 60 + 10)
        #expect(f.recorder.findCalls.value == 180)
        #expect(DispatchLedger(url: f.ledgerURL).entry(id)?.state == .failed)
    }

    @Test func aStartWorkFailureNothingWillFinishFailsTheRunAtOnce() async throws {
        // start-work found the issue's worktree already here and opened no
        // Manager: no session is coming, so the run fails on the first look,
        // not after 15 minutes, with fixed text for the sender.
        let f = try fixture()
        f.recorder.setupFailure.value = (
            "resolve_names", "/Users/someone/Dev/Acme/widgets-7-fix already exists: another session may already work this ticket")
        let id = queue(f, Self.run())
        await pass(f)
        let error = try #require(f.corveil.completions[id]?["error"] as? String)
        #expect(error == MachineDispatchService.setupFailedForSender)
        #expect(!error.contains("/Users/"))
        #expect(f.clock.value.timeIntervalSince(Self.t0) < 60)
        let entry = try #require(DispatchLedger(url: f.ledgerURL).entry(id))
        #expect(entry.state == .failed)
        #expect(entry.error?.contains("start-work failed at resolve_names: /Users/someone/Dev/Acme/widgets-7-fix") == true)
    }

    @Test func onlyAFailureHandedToNoManagerCountsAsOneNothingWillFinish() {
        let url = "https://github.com/acme/widgets/issues/7"
        let since = Self.t0
        func entry(
            at: Date = Self.t0.addingTimeInterval(30), url: String = url, origin: String = "mcp",
            explore: Bool = false, status: String = "error", step: String? = "resolve_names",
            fallback: Bool = false
        ) -> DispatchLogEntry {
            DispatchLogEntry(
                at: at, url: url, origin: origin, explore: explore, status: status, step: step, message: "why",
                fallbackSessionID: fallback ? UUID() : nil, fallbackSessionName: fallback ? "setup widgets-7" : nil,
                noFallbackReason: fallback ? nil : "the ticket already has a worktree")
        }
        func failure(_ entries: [DispatchLogEntry], explore: Bool = false) -> String? {
            MachineDispatchService.setupFailure(in: entries, url: url, since: since, explore: explore)?.step
        }
        #expect(failure([entry()]) == "resolve_names")
        #expect(failure([entry(url: url + "?x=1")]) == "resolve_names")  // compared in canonical form
        // A Manager took it over: it may still set the issue up.
        #expect(failure([entry(fallback: true)]) == nil)
        #expect(failure([entry(at: since.addingTimeInterval(-1))]) == nil)
        #expect(failure([entry(url: "https://github.com/acme/widgets/issues/8")]) == nil)
        #expect(failure([entry(origin: "board")]) == nil)
        #expect(failure([entry(explore: true)]) == nil)
        #expect(failure([entry(explore: true)], explore: true) == "resolve_names")
        #expect(failure([entry(status: "ok", step: nil)]) == nil)
    }

    @Test func aRunCrowdWasStartingWhenItStoppedFinishesWithoutStartingAgain() async throws {
        let f = try fixture()
        let id = UUID().uuidString.lowercased()
        let session = UUID()
        f.recorder.marked.value[session] = id  // the session exists, the run wasn't completed
        f.corveil.runs[id] = Self.run(id)
        f.corveil.claimed.insert(id)
        let destination = MachineHeartbeatService.destinations(in: f.config.value, resolveSecret: { _ in nil }).0[0]
        try DispatchLedger(url: f.ledgerURL).upsert(DispatchLedgerEntry(
            runID: id, state: .started, mode: "work", workspace: "Acme",
            url: "https://github.com/acme/widgets/issues/7", requestedBy: Self.user, source: "interactive",
            destinationID: destination.id, claimedAt: Self.t0, startedAt: Self.t0, runToken: "crv_run_TEST"))
        await pass(f)
        #expect(f.recorder.calls.value.isEmpty)
        #expect((f.corveil.completions[id]?["output"] as? [String: String])?["session_id"] == session.uuidString)
        #expect(DispatchLedger(url: f.ledgerURL).entry(id)?.state == .completed)
    }

    @Test func anUnfinishedRunWhoseDestinationLeftTheConfigIsClosedOnceItsLeaseLapsed() async throws {
        let f = try fixture()
        let id = UUID().uuidString.lowercased()
        try DispatchLedger(url: f.ledgerURL).upsert(DispatchLedgerEntry(
            runID: id, state: .starting, mode: "work", workspace: "Acme",
            url: "https://github.com/acme/widgets/issues/7", requestedBy: Self.user, source: "interactive",
            destinationID: "a-destination-no-longer-configured", claimedAt: Self.t0))
        await pass(f)
        // Corveil may still hold its lease: left alone.
        #expect(DispatchLedger(url: f.ledgerURL).entry(id)?.state == .starting)

        f.advance(MachineDispatchService.sessionTimeout + TimeInterval(MachineDispatchService.leaseSeconds) + 1)
        await pass(f)
        let entry = DispatchLedger(url: f.ledgerURL).entry(id)
        #expect(entry?.state == .failed)
        #expect(entry?.error == MachineDispatchService.orphanError)
        // No key to tell Corveil with, and nothing started.
        #expect(f.corveil.completions[id] == nil)
        #expect(f.recorder.calls.value.isEmpty)
    }

    @Test func aRunInFlightIsntClosedWhileItsGatewaysKeyIsStillBeingRead() async throws {
        // crowd restarted half an hour after a run started, its completion
        // not yet accepted. The gateway's key is an `op://` reference, read
        // in the background: as crowd's loop runs it, the first passes come
        // before the key, and the run isn't taken for an orphan meanwhile.
        let f = try fixture()
        let reference = "op://Private/acme/key"
        for i in f.config.value.workspaces.indices {
            f.config.value.workspaces[i].gateway = WorkspaceGateway(
                baseURL: Self.base, customHeaders: ["x-citadel-api-key": reference])
        }
        f.secret.value = Self.key
        let id = UUID().uuidString.lowercased()
        let session = UUID()
        f.recorder.marked.value[session] = id
        f.corveil.runs[id] = Self.run(id)
        f.corveil.claimed.insert(id)
        let destination = MachineHeartbeatService.destinations(
            in: f.config.value, resolveSecret: { _ in Self.key }).0[0]
        try DispatchLedger(url: f.ledgerURL).upsert(DispatchLedgerEntry(
            runID: id, state: .started, mode: "work", workspace: "Acme",
            url: "https://github.com/acme/widgets/issues/7", requestedBy: Self.user, source: "interactive",
            destinationID: destination.id, claimedAt: Self.t0, startedAt: Self.t0, runToken: "crv_run_TEST"))
        f.advance(30 * 60)

        let slowRead = DispatchSemaphore(value: 0)
        f.readHolds.value[reference] = slowRead
        await f.service.tick(waitForPolls: false)
        await f.service.tick(waitForPolls: false)
        #expect(DispatchLedger(url: f.ledgerURL).entry(id)?.state == .started)

        f.readHolds.value = [:]
        slowRead.signal()
        #expect(await eventually {
            await f.service.tick(waitForPolls: false)
            return f.corveil.completions[id] != nil
        })
        await f.service.drain()
        #expect((f.corveil.completions[id]?["output"] as? [String: String])?["session_id"] == session.uuidString)
        #expect(DispatchLedger(url: f.ledgerURL).entry(id)?.state == .completed)
    }

    @Test func aClaimCorveilRefusesStartsNothing() async throws {
        let f = try fixture()
        let id = queue(f, Self.run())
        f.corveil.claimAnswer[id] = (403, #"{"error":{"type":"not_your_machine","message":"not yours"}}"#)
        await pass(f)
        #expect(f.recorder.calls.value.isEmpty)
        #expect(f.corveil.completions.isEmpty)
        #expect(DispatchLedger(url: f.ledgerURL).entry(id) == nil)
    }

    @Test func noLogLineHoldsTheKey() async throws {
        let f = try fixture()
        queue(f, Self.run(requestedBy: "someone"))
        await pass(f)
        #expect(!f.logs.value.isEmpty)
        #expect(f.logs.value.allSatisfy { !$0.contains(Self.key) })
    }

    // MARK: - Through the real guard

    @Test func createManagersGuardedModeMarksADispatchedPromptAndTheDispatchBudgetStandsIn() async throws {
        let id = UUID()
        let plan = DispatchPlan(mode: .manager, workspace: "Acme", url: nil, prompt: "hello", agent: "codex",
                                autonomy: nil, needsApproval: false)
        let params = MachineDispatchService.startParams(plan, runID: id.uuidString)
        let origin = try #require(try MCPWriteOrigin.from(params: params))
        let seen = Box<[String: JSONValue]>([:])
        let limiter = MCPRateLimiter()
        // More than MCP's 3 spawns an hour: the dispatch opt-in's budget binds instead.
        for _ in 0..<5 {
            let result = try await EngineMCPGuard.createManager(origin: origin, params: params, limiter: limiter) { guarded in
                seen.value = guarded
                return ["session_id": .string(UUID().uuidString)]
            }
            #expect(result["marked_as"] == .string("[via Corveil dispatch: \(id.uuidString.lowercased())]"))
        }
        #expect(seen.value["prompt"] == .string("[via Corveil dispatch: \(id.uuidString.lowercased())] hello"))
        #expect(seen.value["workspace"] == .string("Acme"))
        #expect(seen.value["agent_kind"] == .string("codex"))
    }

    @Test func aWorkRunWhoseWorkspaceHoldsNoCloneIsRefusedWhenAnotherOrgsWorkspaceWouldGetIt() async throws {
        // Acme (gateway A) claims acme/* but holds no clone of acme/api. Beta
        // (gateway B, another org's) doesn't list it but holds the only
        // clone, so start-work would set the issue up in Beta, on B's key.
        // The run passes every naming check for Acme, and must still not start.
        let f = try fixture(settings: MachineDispatchSettings(
            enabled: true, workspaces: ["Acme", "Beta"], kinds: [.work, .explore]))
        f.config.value.workspaces[0].alwaysInclude = ["acme/*"]
        let gatewayB = WorkspaceGateway(
            baseURL: "https://corveil-b.example", customHeaders: ["x-citadel-api-key": "Bearer \(Self.keyB)"])
        f.config.value.workspaces.append(WorkspaceInfo(
            name: "Beta", alwaysInclude: [], uploadSessionLogs: true, gateway: gatewayB))
        f.placement.issue.value["https://github.com/acme/api/issues/4"] = "Beta"
        f.placement.issue.value["https://github.com/acme/api/issues/5"] = "Beta"
        let pinned = queue(f, Self.run(ticketURL: "https://github.com/acme/api/issues/4"))
        let routed = queue(f, Self.run(routed: true, mode: "explore", ticketURL: "https://github.com/acme/api/issues/5"))
        f.corveil.onlyAt[pinned] = "corveil.example"
        f.corveil.onlyAt[routed] = "corveil.example"
        await pass(f)
        #expect(f.recorder.calls.value.isEmpty)
        let error = try #require(f.corveil.completions[pinned]?["error"] as? String)
        #expect(error.hasPrefix("refused by this machine (workspace): "))
        #expect(error.contains("holds a clone"))
        // The other workspace isn't named to the run's org.
        #expect(!error.contains("Beta"))
        #expect(!f.corveil.claimed.contains(routed))

        // With a clone in Acme, start-work places it there: it starts, and
        // work-on-issue is told the workspace, so start-work refuses any other.
        f.placement.issue.value = [:]
        f.recorder.workSession.value = (UUID(), "acme-api-6")
        let fine = queue(f, Self.run(ticketURL: "https://github.com/acme/api/issues/6"))
        f.corveil.onlyAt[fine] = "corveil.example"
        f.advance(15)
        await pass(f)
        #expect(f.recorder.methods() == ["work-on-issue"])
        #expect(f.recorder.params("work-on-issue")?["workspace"] == .string("Acme"))
        #expect(f.corveil.completions[fine]?["error"] == nil)
        // The routed run stays left in the queue: gateway B's listing, which
        // lacks it, doesn't make this machine look at it, or log it, again.
        #expect(!f.corveil.claimed.contains(routed))
        #expect(f.logs.value.filter { $0.contains("run \(routed) left in the queue") }.count == 1)
    }

    @Test func livePlacementFollowsStartWorkToTheWorkspaceWhoseFolderHoldsTheClone() throws {
        // The reviewer's case on real folders: the policy reads placement the
        // way start-work does (StartWorkPlacement.resolve over the scans).
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("dispatch-placement-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        func clone(_ workspace: String, _ folder: String, origin: String) throws {
            let git = root.appendingPathComponent("\(workspace)/\(folder)/.git")
            try FileManager.default.createDirectory(at: git, withIntermediateDirectories: true)
            try "[remote \"origin\"]\n\turl = \(origin)\n"
                .write(to: git.appendingPathComponent("config"), atomically: true, encoding: .utf8)
        }
        try FileManager.default.createDirectory(at: root.appendingPathComponent("Acme"), withIntermediateDirectories: true)
        try clone("Beta", "api", origin: "https://github.com/acme/api.git")
        var config = AppConfig()
        config.workspaces = [
            WorkspaceInfo(name: "Acme", alwaysInclude: ["acme/*"]),
            WorkspaceInfo(name: "Beta", alwaysInclude: []),
        ]
        let url = "https://github.com/acme/api/issues/4"
        let before = DispatchPlacement.live(devRoot: root.path, config: config)
        #expect(before.workspaceForIssue(url) == "Beta")
        #expect(!before.hasClone("Acme", "acme/api"))
        #expect(before.hasClone("Beta", "acme/api"))

        func decide(_ placement: DispatchPlacement) throws -> DispatchDecision {
            let context = DispatchPolicyContext(
                machineID: Self.machineID,
                settings: MachineDispatchSettings(enabled: true, workspaces: ["Acme"], kinds: [.work]),
                userID: Self.user, destinationWorkspaces: ["Acme"], config: config, placement: placement,
                installedAgents: ["claude-code"], startsLastHour: 0)
            return MachineDispatchPolicy.decide(try #require(CrowSessionRun.parse(Self.run(ticketURL: url))), context: context)
        }
        guard case .refuse(let check, let reason) = try decide(before) else {
            Issue.record("expected a refusal while only Beta holds a clone")
            return
        }
        #expect(check == "workspace")
        #expect(!reason.contains("Beta"))

        try clone("Acme", "api", origin: "git@github.com:acme/api.git")
        let after = DispatchPlacement.live(devRoot: root.path, config: config)
        #expect(after.workspaceForIssue(url) == "Acme")
        guard case .start(let plan) = try decide(after) else {
            Issue.record("expected a start once Acme holds a clone")
            return
        }
        #expect(plan.workspace == "Acme")
    }

    // MARK: - Ticketless work (crow#1823)

    func ticketlessFixture() throws -> Fixture {
        let f = try fixture()
        try ExperimentFlags.startTrial(.threadsChildren, now: Self.t0, in: &f.config.value)
        f.config.value.sdkRuntime = SDKRuntimeSettings(enabled: true, byKind: ["work": .sdk])
        return f
    }

    @Test func aTicketlessWorkRunStartsATopLevelChildSessionInItsOwnWorkspace() async throws {
        let f = try ticketlessFixture()
        let session = UUID()
        f.recorder.results.value["spawn-child"] = [
            "session_id": .string(session.uuidString), "name": .string("widgets-fix-flaky-test"),
        ]
        let id = queue(f, Self.run(ticketURL: nil, prompt: "Fix the flaky test", repo: "acme/widgets",
                                   autonomy: "full-send"))
        await pass(f)
        #expect(f.recorder.methods() == ["spawn-child", "set-autonomy"])
        let params = try #require(f.recorder.params("spawn-child"))
        #expect(params["workspace"] == .string("Acme"))
        #expect(params["repo"] == .string("acme/widgets"))
        #expect(params["task"] == .string("Fix the flaky test"))
        // No parent: a top-level ticketless session.
        #expect(params["parent_session_id"] == nil)
        #expect(params["url"] == nil)
        let origin = try #require(try MCPWriteOrigin.from(params: params))
        #expect(origin.caller.kind == .dispatch)
        #expect(origin.caller.sessionID == nil)
        #expect(f.recorder.params("set-autonomy")?["autonomy"] == .string("send"))
        // Its id comes back from the RPC: nothing is looked for.
        #expect(f.recorder.findCalls.value == 0)
        let output = try #require(f.corveil.completions[id]?["output"] as? [String: String])
        #expect(output["session_id"] == session.uuidString)
        #expect(output["start_warning"] == nil)
        #expect(DispatchLedger(url: f.ledgerURL).entry(id)?.state == .completed)
    }

    // MARK: - A session that isn't working on the run

    static let localWarning = "The session was created, but its agent didn't start: no runtime. "
        + "Start it with: crow start-agent --session X --prompt-file /Users/someone/Dev/.crow/prompt.md"

    @Test func aChildSessionWhoseAgentDidntStartIsReportedToTheSender() async throws {
        let f = try ticketlessFixture()
        let session = UUID()
        f.recorder.results.value["spawn-child"] = [
            "session_id": .string(session.uuidString), "name": .string("widgets-fix"),
            "agent_started": .bool(false), "warning": .string(Self.localWarning),
        ]
        let id = queue(f, Self.run(ticketURL: nil, prompt: "Fix the flaky test", repo: "acme/widgets"))
        await pass(f)
        let output = try #require(f.corveil.completions[id]?["output"] as? [String: String])
        #expect(output["session_id"] == session.uuidString)
        #expect(output["start_warning"] == MachineDispatchService.senderStartWarning(mode: "work"))
        #expect(output["start_warning"]?.contains("agent didn't start") == true)
        // The RPC's own text names local paths: it stays on this machine.
        #expect(output.values.allSatisfy { !$0.contains("/Users/") })
        let entry = try #require(DispatchLedger(url: f.ledgerURL).entry(id))
        #expect(entry.state == .completed)
        #expect(entry.startWarning == Self.localWarning)
        let shown = MachineDispatchService.entryJSON(entry).objectValue
        #expect(shown?["start_warning"] == .string(Self.localWarning))
        #expect(f.logs.value.contains { $0.contains("run \(id): \(Self.localWarning)") })
    }

    @Test func aManagerThatDidntGetItsPromptIsReportedToTheSender() async throws {
        let f = try fixture()
        let session = UUID()
        f.recorder.results.value["create-manager"] = [
            "session_id": .string(session.uuidString), "name": .string("mgr"), "seeded": .bool(false),
            "warning": .string("The Manager launched without its prompt (/Users/someone/brief.md was not written)."),
        ]
        let id = queue(f, Self.run(mode: "manager", ticketURL: nil, prompt: "Look into the flaky test"))
        await pass(f)
        let output = try #require(f.corveil.completions[id]?["output"] as? [String: String])
        #expect(output["session_id"] == session.uuidString)
        #expect(output["start_warning"] == MachineDispatchService.senderStartWarning(mode: "manager"))
        #expect(output["start_warning"]?.contains("without its prompt") == true)
        #expect(output.values.allSatisfy { !$0.contains("/Users/") })
        #expect(DispatchLedger(url: f.ledgerURL).entry(id)?.startWarning?.contains("brief.md") == true)
    }

    @Test func startWarningReadsOnlyASessionThatIsntWorking() {
        typealias S = MachineDispatchService
        #expect(S.startWarning(["session_id": .string("x")]) == nil)
        #expect(S.startWarning(["agent_started": .bool(true), "warning": .string("base branch fell back")]) == nil)
        #expect(S.startWarning(["seeded": .bool(true)]) == nil)
        #expect(S.startWarning(["agent_started": .bool(false)]) == "the session was created, but its agent didn't start")
        #expect(S.startWarning(["seeded": .bool(false)]) == "the Manager opened without its prompt")
        #expect(S.startWarning(["seeded": .bool(false), "warning": .string("w")]) == "w")
    }

    /// Each ticketless check, as the run that fails it and how the machine is set up.
    static var ticketlessRefusals: [(check: String, flag: Bool, sdk: Bool, run: [String: Any])] { [
        ("ticketless", false, true, run(ticketURL: nil, prompt: "Fix it", repo: "acme/widgets")),
        ("ticketless", true, false, run(ticketURL: nil, prompt: "Fix it", repo: "acme/widgets")),
        ("request", true, true, run(ticketURL: nil, prompt: "Fix it")),
        ("request", true, true, run(ticketURL: nil, prompt: "Fix it", repo: "../widgets")),
        ("request", true, true, run(mode: "explore", ticketURL: nil, prompt: "Look around", repo: "acme/widgets")),
        ("request", true, true, run(prompt: "Fix it", repo: "acme/widgets")),
        ("repo", true, true, run(ticketURL: nil, prompt: "Fix it", repo: "acme/secret")),
        ("repo", true, true, run(ticketURL: nil, prompt: "Fix it", repo: "acme/uncloned")),
        ("agent", true, true, run(ticketURL: nil, prompt: "Fix it", repo: "acme/widgets", agent: "codex")),
        ("prompt", true, true, run(ticketURL: nil, prompt: String(repeating: "x", count: 70_000), repo: "acme/widgets")),
    ] }

    @Test(arguments: 0..<ticketlessRefusals.count)
    func aTicketlessRunThatFailsACheckIsRefusedNamingIt(index: Int) throws {
        let (check, flag, sdk, raw) = Self.ticketlessRefusals[index]
        var config = AppConfig()
        config.workspaces = Self.workspaces()
        config.workspaces[0].alwaysInclude = ["acme/widgets", "acme/uncloned"]
        if flag { try ExperimentFlags.startTrial(.threadsChildren, now: Self.t0, in: &config) }
        if sdk { config.sdkRuntime = SDKRuntimeSettings(enabled: true, byKind: ["work": .sdk]) }
        let placement = PlacementFake()
        placement.noClone.value = ["Acme|acme/uncloned"]
        let context = DispatchPolicyContext(
            machineID: Self.machineID,
            settings: MachineDispatchSettings(enabled: true, workspaces: ["Acme"], kinds: [.work, .explore]),
            userID: Self.user, destinationWorkspaces: ["Acme"], config: config, placement: placement.make(config),
            installedAgents: ["claude-code", "codex"], startsLastHour: 0)
        let decision = MachineDispatchPolicy.decide(try #require(CrowSessionRun.parse(raw)), context: context)
        guard case .refuse(let got, _) = decision else {
            Issue.record("expected a refusal (\(check)), got \(decision)")
            return
        }
        #expect(got == check)
    }

    // MARK: - Autonomy

    @Test func anAutonomyThatCouldntBeSetReachesTheSender() async throws {
        let f = try fixture()
        let session = UUID()
        f.recorder.workSession.value = (session, "acme-7")
        f.recorder.failures.value["set-autonomy"] = "the session is gone"
        let id = queue(f, Self.run(autonomy: "full-stop"))
        await pass(f)
        let done = try #require(f.corveil.completions[id])
        let output = try #require(done["output"] as? [String: String])
        #expect(output["session_id"] == session.uuidString)
        #expect(output["autonomy_error"] == "couldn't set full-stop on the session; `crow machine dispatch show` on "
            + "that machine has the reason")
        let entry = try #require(DispatchLedger(url: f.ledgerURL).entry(id))
        #expect(entry.state == .completed)
        #expect(entry.autonomyError == output["autonomy_error"])
        // The RPC's own error stays here.
        #expect(entry.autonomyDetail == "couldn't set full-stop on the session: the session is gone")
        // Kept from the claim, so a restart could set it again.
        #expect(entry.autonomy == "full-stop")
    }

    /// What a crowd that stopped mid-run left: a full-stop work run whose
    /// RPC answered, its session not confirmed yet.
    func leaveUnconfirmedFullStopRun(_ f: Fixture) throws -> String {
        let id = UUID().uuidString.lowercased()
        f.corveil.runs[id] = Self.run(id, autonomy: "full-stop")
        f.corveil.claimed.insert(id)
        let destination = MachineHeartbeatService.destinations(in: f.config.value, resolveSecret: { _ in nil }).0[0]
        try DispatchLedger(url: f.ledgerURL).upsert(DispatchLedgerEntry(
            runID: id, state: .started, mode: "work", workspace: "Acme",
            url: "https://github.com/acme/widgets/issues/7", requestedBy: Self.user, source: "interactive",
            destinationID: destination.id, claimedAt: Self.t0, startedAt: Self.t0, autonomy: "full-stop",
            runToken: "crv_run_TEST"))
        return id
    }

    /// Whether the session was found already marked with the run (crowd
    /// stopped after marking it) or found by its issue (before).
    @Test(arguments: [false, true])
    func aRestartedCrowdSetsTheRunsAutonomyOnTheSessionItFinds(marked: Bool) async throws {
        let f = try fixture()
        let id = try leaveUnconfirmedFullStopRun(f)
        let session = UUID()
        if marked {
            f.recorder.marked.value[session] = id
        } else {
            f.recorder.workSession.value = (session, "acme-7")
        }
        await pass(f)
        #expect(f.recorder.methods() == ["set-autonomy"])
        let params = try #require(f.recorder.params("set-autonomy"))
        #expect(params["session_id"] == .string(session.uuidString))
        #expect(params["autonomy"] == .string("stop"))
        let output = try #require(f.corveil.completions[id]?["output"] as? [String: String])
        #expect(output["session_id"] == session.uuidString)
        #expect(output["autonomy_error"] == nil)
        #expect(DispatchLedger(url: f.ledgerURL).entry(id)?.state == .completed)
    }

    @Test func aRestartedCrowdThatCantSetTheAutonomyTellsTheSender() async throws {
        let f = try fixture()
        let id = try leaveUnconfirmedFullStopRun(f)
        f.recorder.workSession.value = (UUID(), "acme-7")
        f.recorder.failures.value["set-autonomy"] = "the session is gone"
        await pass(f)
        let output = try #require(f.corveil.completions[id]?["output"] as? [String: String])
        #expect(output["autonomy_error"]?.hasPrefix("couldn't set full-stop on the session;") == true)
        let entry = try #require(DispatchLedger(url: f.ledgerURL).entry(id))
        #expect(entry.state == .completed)
        #expect(entry.autonomyError == output["autonomy_error"])
        #expect(entry.autonomyDetail?.contains("the session is gone") == true)
    }

    /// What set-autonomy can answer with `ok` while the mode isn't fully in
    /// force, and what the sender is told.
    static let inertAutonomy: [(result: [String: JSONValue], sender: String, detail: String)] = [
        // session.autonomy off: stored, does nothing.
        (["ok": .bool(true), "autonomy_enabled": .bool(false), "autonomy": .null, "autonomy_set": .string("stop"),
          "warning": .string("session.autonomy is off for this session, so the mode is stored but does nothing yet")],
         "full-stop is stored on the session but isn't in force there",
         "session.autonomy is off for this session"),
        // In force, but full-stop's disarm failed on the session's PR.
        (["ok": .bool(true), "autonomy_enabled": .bool(true), "autonomy": .string("stop"),
          "warning": .string("couldn't remove crow:merge from https://github.com/acme/widgets/pull/9: HTTP 502")],
         "full-stop is set, but crowd couldn't take the session's pull request off every automated-merge path",
         "couldn't remove crow:merge"),
        // Another mode in force than the one set.
        (["ok": .bool(true), "autonomy_enabled": .bool(true), "autonomy": .string("send")],
         "full-stop is stored on the session but isn't in force there",
         "mode send in force"),
    ]

    @Test(arguments: 0..<inertAutonomy.count)
    func aMergeModeThatIsntInForceReachesTheSender(index: Int) async throws {
        let f = try fixture()
        let (result, sender, detail) = Self.inertAutonomy[index]
        f.recorder.workSession.value = (UUID(), "acme-7")
        f.recorder.results.value["set-autonomy"] = result
        let id = queue(f, Self.run(autonomy: "full-stop"))
        await pass(f)
        let output = try #require(f.corveil.completions[id]?["output"] as? [String: String])
        #expect(output["autonomy_error"]?.hasPrefix(sender) == true, "\(output)")
        #expect(output.values.allSatisfy { !$0.contains("github.com") })
        let entry = try #require(DispatchLedger(url: f.ledgerURL).entry(id))
        #expect(entry.state == .completed)
        #expect(entry.autonomyDetail?.contains(detail) == true, "\(entry.autonomyDetail ?? "nil")")
        #expect(f.logs.value.contains { $0.contains(detail) })
    }

    @Test func aMergeModeThisMachineCantEnforceIsRefusedBeforeTheClaim() async throws {
        let f = try fixture(autonomyFlag: false)
        let pinned = queue(f, Self.run(autonomy: "full-stop"))
        let routed = queue(f, Self.run(routed: true, ticketURL: "https://github.com/acme/widgets/issues/8",
                                       autonomy: "full-send"))
        await pass(f)
        #expect(f.recorder.calls.value.isEmpty)
        let error = try #require(f.corveil.completions[pinned]?["error"] as? String)
        #expect(error == "refused by this machine (autonomy): it asks for full-stop, but the session.autonomy trial "
            + "is off on this machine, so the mode would do nothing (crow flag on session.autonomy)")
        // Routed: left for a machine that can enforce it.
        #expect(!f.corveil.claimed.contains(routed))

        // A run that asks for no mode still starts.
        f.recorder.workSession.value = (UUID(), "acme-9")
        let plain = queue(f, Self.run(ticketURL: "https://github.com/acme/widgets/issues/9"))
        f.advance(15)
        await pass(f)
        #expect(f.recorder.methods() == ["work-on-issue"])
        #expect(f.corveil.completions[plain]?["error"] == nil)
    }

    // MARK: - Completing

    @Test func aCompletionThatTimesOutIsSentAgainWhileTheLeaseHolds() async throws {
        let f = try fixture()
        f.recorder.workSession.value = (UUID(), "acme-7")
        f.corveil.completeTimeouts = 2
        let id = queue(f, Self.run())
        await pass(f)
        let sent = f.corveil.requests.filter { $0.url?.path.hasSuffix("/\(id)/complete") == true }
        #expect(sent.count == 3)
        #expect(f.corveil.completions[id]?["error"] == nil)
        #expect(DispatchLedger(url: f.ledgerURL).entry(id)?.state == .completed)
    }

    @Test func aCompletionCorveilNeverAcceptedStaysInFlightAndThePollSendsItAgain() async throws {
        let f = try fixture()
        let session = UUID()
        f.recorder.workSession.value = (session, "acme-7")
        f.corveil.completeTimeouts = 1_000
        let id = queue(f, Self.run())
        await pass(f)
        var entry = try #require(DispatchLedger(url: f.ledgerURL).entry(id))
        // Not recorded as a success Corveil never heard about.
        #expect(entry.state == .started)
        #expect(entry.sessionID == session.uuidString)
        #expect(entry.error?.hasPrefix(MachineDispatchService.completionPending) == true)
        let attempts = f.corveil.requests.filter { $0.url?.path.hasSuffix("/\(id)/complete") == true }.count
        #expect(attempts == MachineDispatchService.completionAttempts)
        let status = await f.service.status()
        #expect(status["in_flight"]?.arrayValue?.count == 1)

        // Corveil answers again: a later poll sends it, once it is due.
        f.corveil.completeTimeouts = 0
        f.advance(60)
        await pass(f)
        #expect(f.corveil.completions[id] == nil)
        f.advance(MachineDispatchService.completionRepoll)
        await pass(f)
        let output = try #require(f.corveil.completions[id]?["output"] as? [String: String])
        #expect(output["session_id"] == session.uuidString)
        entry = try #require(DispatchLedger(url: f.ledgerURL).entry(id))
        #expect(entry.state == .completed)
        #expect(entry.error == nil)
    }

    @Test func aCompletionLeftForARestartedCrowdIsSentWithTheClaimsRunToken() async throws {
        // The fake Corveil requires the run token on complete, as Corveil can.
        let f = try fixture()
        let session = UUID()
        f.recorder.workSession.value = (session, "acme-7")
        f.corveil.completeTimeouts = 1_000
        let id = queue(f, Self.run())
        await pass(f)
        // In flight, with the claim's token kept for whoever completes it,
        // and shown or logged nowhere.
        #expect(DispatchLedger(url: f.ledgerURL).entry(id)?.runToken == "crv_run_TEST")
        let status = await f.service.status()
        #expect(!"\(status)".contains("crv_run_"))
        #expect(f.logs.value.allSatisfy { !$0.contains("crv_run_") })

        // crowd restarts, and Corveil answers again.
        f.corveil.completeTimeouts = 0
        let again = f.restarted()
        await again.tick()
        await again.drain()
        let output = try #require(f.corveil.completions[id]?["output"] as? [String: String])
        #expect(output["session_id"] == session.uuidString)
        let completes = f.corveil.requests.filter { $0.url?.path.hasSuffix("/\(id)/complete") == true }
        #expect(completes.last?.value(forHTTPHeaderField: "Authorization") == "Bearer crv_run_TEST")
        let entry = try #require(DispatchLedger(url: f.ledgerURL).entry(id))
        #expect(entry.state == .completed)
        // Finished: the ledger holds no token any more.
        #expect(entry.runToken == nil)
        #expect(try !String(contentsOf: f.ledgerURL, encoding: .utf8).contains("crv_run_"))
    }

    @Test func aCompletionWhoseAnswerWasLostIsConfirmedFromTheRun() async throws {
        let f = try fixture()
        let session = UUID()
        f.recorder.workSession.value = (session, "acme-7")
        f.corveil.lostCompleteReplies = 1
        f.corveil.repeatCompletionConflicts = true
        let id = queue(f, Self.run())
        await pass(f)
        // The first try landed; the second met "not running", and the run
        // itself shows the session.
        #expect(DispatchLedger(url: f.ledgerURL).entry(id)?.state == .completed)
    }

    // MARK: - Keys that resolve late

    @Test func anOpKeyThatResolvesLateIsPolledAndItsInFlightRunsResumed() async throws {
        let f = try fixture()
        let reference = WorkspaceGateway(
            baseURL: Self.base, customHeaders: ["x-citadel-api-key": "op://Private/corveil/key"])
        for i in f.config.value.workspaces.indices { f.config.value.workspaces[i].gateway = reference }
        // What a previous crowd left: a started run with its session.
        var resolved = f.config.value
        for i in resolved.workspaces.indices {
            resolved.workspaces[i].gateway = WorkspaceGateway(
                baseURL: Self.base, customHeaders: ["x-citadel-api-key": "Bearer \(Self.key)"])
        }
        let destination = try #require(
            MachineHeartbeatService.destinations(in: resolved, resolveSecret: { _ in nil }).0.first)
        let id = UUID().uuidString.lowercased()
        let session = UUID()
        f.corveil.runs[id] = Self.run(id)
        f.corveil.claimed.insert(id)
        try DispatchLedger(url: f.ledgerURL).upsert(DispatchLedgerEntry(
            runID: id, state: .started, mode: "work", workspace: "Acme", url: nil, requestedBy: Self.user,
            source: "interactive", destinationID: destination.id, claimedAt: Self.t0, startedAt: Self.t0,
            finishedAt: nil, sessionID: session.uuidString, sessionName: "acme-7", error: nil, approvedBy: nil,
            runToken: "crv_run_TEST"))

        await pass(f)
        #expect(f.corveil.requests.isEmpty)
        var status = await f.service.status()
        #expect(status["active"] == .bool(true))
        #expect(status["unresolved_keys"] == .bool(true))
        #expect(status["not_polling"]?.stringValue?.contains("op://") == true)

        // 1Password unlocked: read again at the heartbeat's interval, not before.
        f.secret.value = Self.key
        f.advance(60)
        await pass(f)
        #expect(f.corveil.requests.isEmpty)
        f.advance(MachineHeartbeatService.unresolvedRetry)
        await pass(f)
        #expect(f.corveil.paths("GET").contains("/api/worker-runs"))
        let output = try #require(f.corveil.completions[id]?["output"] as? [String: String])
        #expect(output["session_id"] == session.uuidString)
        #expect(DispatchLedger(url: f.ledgerURL).entry(id)?.state == .completed)
        status = await f.service.status()
        #expect(status["unresolved_keys"] == .bool(false))
        #expect(status["not_polling"] == .null)
        #expect(f.logs.value.filter { $0.contains("didn't resolve") }.count == 1)
    }

    // MARK: - The policy on its own

    @Test func aURLMustBeTrackedByTheRunsOwnWorkspace() throws {
        var config = AppConfig()
        config.workspaces = Self.workspaces()
        // acme/secret is tracked, but by Other, not by Acme.
        let refused = MachineDispatchPolicy.trackedURL(
            "https://github.com/acme/secret/issues/1", kind: .issue, workspace: "Acme", config: config)
        guard case .failure(let problem) = refused else {
            Issue.record("expected a refusal")
            return
        }
        #expect(problem.message.contains("isn't tracked by workspace \"Acme\""))
        let ok = MachineDispatchPolicy.trackedURL(
            "http://github.com/acme/widgets/issues/1#top", kind: .issue, workspace: "Acme", config: config)
        #expect(ok == .success("https://github.com/acme/widgets/issues/1"))
    }

    @Test func nothingIsDecidedWhileTheKeysOwnerIsUnknown() throws {
        // A run gets one attempt: with `whoami` not answered, the owner's
        // run, a stranger's and one with no request all wait, and none is
        // refused. A run pinned to another machine is still skipped.
        var config = AppConfig()
        config.workspaces = Self.workspaces()
        let context = DispatchPolicyContext(
            machineID: Self.machineID,
            settings: MachineDispatchSettings(enabled: true, workspaces: ["Acme"], kinds: [.work]),
            userID: nil, destinationWorkspaces: ["Acme", "Other"], config: config,
            placement: PlacementFake().make(config), installedAgents: ["claude-code"], startsLastHour: 0)
        let waits = DispatchDecision.wait(reason: MachineDispatchPolicy.ownerUnknownReason)
        for raw in [Self.run(), Self.run(requestedBy: "user-someone-else"), Self.run(ticketURL: nil)] {
            let run = try #require(CrowSessionRun.parse(raw))
            #expect(MachineDispatchPolicy.decide(run, context: context) == waits)
        }
        var elsewhere = try #require(CrowSessionRun.parse(Self.run()))
        elsewhere.requiredCaps = ["crow", "host:\(UUID().uuidString)"]
        #expect(MachineDispatchPolicy.decide(elsewhere, context: context) == .skip)
    }

    @Test func aRunPinnedToAnotherMachineOrAlreadyTriedIsSkipped() throws {
        var config = AppConfig()
        config.workspaces = Self.workspaces()
        let context = DispatchPolicyContext(
            machineID: Self.machineID,
            settings: MachineDispatchSettings(enabled: true, workspaces: ["Acme"], kinds: [.work]),
            userID: Self.user, destinationWorkspaces: ["Acme", "Other"], config: config,
            placement: PlacementFake().make(config), installedAgents: ["claude-code"], startsLastHour: 0)
        var other = try #require(CrowSessionRun.parse(Self.run()))
        other.requiredCaps = ["crow", "host:\(UUID().uuidString)"]
        #expect(MachineDispatchPolicy.decide(other, context: context) == .skip)
        var retried = try #require(CrowSessionRun.parse(Self.run()))
        retried.attempts = 1
        #expect(MachineDispatchPolicy.decide(retried, context: context) == .skip)
        let fine = try #require(CrowSessionRun.parse(Self.run()))
        guard case .start(let plan) = MachineDispatchPolicy.decide(fine, context: context) else {
            Issue.record("expected a start")
            return
        }
        #expect(plan.rpc == "work-on-issue")
        #expect(!plan.needsApproval)
    }
}
