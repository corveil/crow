import CrowCore
import CrowEngine
import CrowIPC
import CrowPersistence
import Foundation
import HTTPTypes
import Hummingbird
import HummingbirdTesting
import NIOConcurrencyHelpers
import Testing
@testable import CrowDaemon

/// ADR 0055: finding the operator's other Crows. Tailscale is a scripted
/// answer, each machine's reply is scripted by address, and the clock is the
/// test's. Nothing runs `tailscale` or reaches the network.
@Suite("Crows on the tailnet")
struct TailnetPeerServiceTests {
    static let mini = "BBBB0000-0000-4000-8000-0000000000B1"
    static let box = "CCCC0000-0000-4000-8000-0000000000C1"
    static let t0 = Date(timeIntervalSince1970: 1_798_800_000)

    final class World: @unchecked Sendable {
        struct Machine {
            var id: String
            var name: String
            var os = "macOS"
            var online = true
            var user = 1
        }

        private let lock = NSLock()
        private var _machines: [Machine] = []
        private var _answers: [String: PeerProbe.Answer] = [:]
        private var _asked: [String] = []
        private var _reads = 0
        private var _failure: TailscaleCLI.Failure?
        private var _running = true
        private var _serve = "{}"
        private var _now = TailnetPeerServiceTests.t0
        private var _config = AppConfig()

        private func locked<T>(_ body: () -> T) -> T { lock.withLock(body) }
        var machines: [Machine] { get { locked { _machines } } set { locked { _machines = newValue } } }
        var answers: [String: PeerProbe.Answer] { get { locked { _answers } } set { locked { _answers = newValue } } }
        var asked: [String] { get { locked { _asked } } set { locked { _asked = newValue } } }
        var reads: Int { locked { _reads } }
        var failure: TailscaleCLI.Failure? { get { locked { _failure } } set { locked { _failure = newValue } } }
        var running: Bool { get { locked { _running } } set { locked { _running = newValue } } }
        var serve: String { get { locked { _serve } } set { locked { _serve = newValue } } }
        var now: Date { get { locked { _now } } set { locked { _now = newValue } } }
        var config: AppConfig { get { locked { _config } } set { locked { _config = newValue } } }

        func turn(_ spec: ExperimentSpec, on: Bool) {
            var c = config
            if on { try? ExperimentFlags.startTrial(spec, now: now, in: &c) } else { ExperimentFlags.turnOff(spec, in: &c) }
            config = c
        }

        func status() -> Result<Data, TailscaleCLI.Failure> {
            locked { _reads += 1 }
            if let failure { return .failure(failure) }
            var peers: [String: Any] = [:]
            for m in machines {
                peers["key-\(m.id)"] = [
                    "ID": m.id, "DNSName": "\(m.name).example.ts.net.", "OS": m.os, "Online": m.online, "UserID": m.user,
                ] as [String: Any]
            }
            let object: [String: Any] = [
                "BackendState": running ? "Running" : "Stopped",
                "Self": ["ID": "nSELF", "DNSName": "laptop.example.ts.net.", "OS": "macOS", "Online": true, "UserID": 1],
                "Peer": peers, "User": ["1": ["LoginName": "me@example.com"]],
            ]
            return .success(try! JSONSerialization.data(withJSONObject: object))
        }

        func ask(_ url: String) -> PeerProbe.Answer {
            locked {
                _asked.append(url)
                return _answers[url] ?? .noAnswer("could not connect")
            }
        }
    }

    struct Fixture {
        let world = World()
        let identity = MachineIdentityStore(
            url: FileManager.default.temporaryDirectory
                .appendingPathComponent("tailnet-\(UUID().uuidString)").appendingPathComponent("machine.json"),
            platformUUID: { "TEST-PLATFORM-UUID" }, log: { _ in })
        let service: TailnetPeerService

        init(on: Bool = true) {
            let world = self.world
            service = TailnetPeerService(
                devRoot: "/nonexistent", httpPort: 8787, identity: identity,
                tailscale: TailscaleCLI(
                    status: { world.status() },
                    serveStatus: { world.failure.map { .failure($0) } ?? .success(Data(world.serve.utf8)) }),
                ask: { world.ask($0) }, loadConfig: { _ in world.config }, defaultLabel: { "laptop" },
                build: { "1.2.3+abc1234" }, now: { world.now }, log: { _ in })
            if on { world.turn(.machinesTailnet, on: true) }
        }

        func list(_ key: String) async -> [[String: JSONValue]] {
            (await service.snapshot()[key]?.arrayValue ?? []).compactMap(\.objectValue)
        }

        /// `node: reason` for each machine that isn't a peer.
        func others() async -> [String: String] {
            Dictionary(uniqueKeysWithValues: await list("others").map {
                ($0["node"]?.stringValue ?? "", $0["reason"]?.stringValue ?? "")
            })
        }
    }

    static func crow(_ id: String, _ label: String = "Mac mini") -> PeerProbe.Answer {
        .crow(CrowPeerDescriptor(machineID: id, label: label, build: "1.2.3+abc1234"))
    }

    // MARK: Finding

    @Test func offAsksNothingAndListsNothing() async {
        let f = Fixture(on: false)
        f.world.machines = [.init(id: "nMINI", name: "mac-mini")]
        #expect(await f.service.tick() == TailnetPeerService.offInterval)
        await f.service.refresh()
        let out = await f.service.snapshot()
        #expect(f.world.reads == 0)
        #expect(f.world.asked.isEmpty)
        #expect(out["flag"]?.objectValue?["on"] == .bool(false))
        #expect(out["peers"] == .array([]))
        #expect(out["tailscale"]?.objectValue?["state"] == .null)
    }

    @Test func findsTheOperatorsCrowsAndSaysWhyTheRestAreNot() async throws {
        let f = Fixture()
        f.world.machines = [
            .init(id: "nMINI", name: "mac-mini"),
            .init(id: "nBOX", name: "box", os: "linux"),
            .init(id: "nWEB", name: "web", os: "linux"),
            .init(id: "nOFF", name: "asleep", online: false),
            .init(id: "nPHONE", name: "phone", os: "iOS"),
            .init(id: "nWIN", name: "pc", os: "windows"),
            .init(id: "nTHEIRS", name: "theirs", user: 2),
        ]
        f.world.answers = [
            "https://mac-mini.example.ts.net": Self.crow(Self.mini),
            "https://web.example.ts.net": .notCrow,
        ]
        #expect(await f.service.tick() == TailnetPeerService.interval)
        // Never a phone, a Windows machine, another person's or one offline.
        #expect(Set(f.world.asked) == ["https://mac-mini.example.ts.net", "https://box.example.ts.net",
                                       "https://web.example.ts.net"])
        let out = await f.service.snapshot()
        #expect(out["version"] == .int(1))
        let peers = await f.list("peers")
        #expect(peers.count == 1)
        let peer = try #require(peers.first)
        #expect(peer["machine_id"] == .string(Self.mini))
        #expect(peer["label"] == .string("Mac mini"))
        #expect(peer["protocol"] == .int(1))
        #expect(peer["web_url"] == .string("https://mac-mini.example.ts.net"))
        #expect(peer["owner"] == .string("me@example.com"))
        #expect(peer["reachable"] == .bool(true))
        #expect(await f.others() == ["box": "no_answer", "web": "not_crow", "asleep": "offline"])
    }

    @Test func aMachineThatIsNotACrowIsAskedAgainLaterAndACrowEveryPass() async {
        let f = Fixture()
        f.world.machines = [.init(id: "nMINI", name: "mac-mini"), .init(id: "nWEB", name: "web")]
        f.world.answers = ["https://mac-mini.example.ts.net": Self.crow(Self.mini), "https://web.example.ts.net": .notCrow]
        await f.service.tick()
        f.world.asked = []
        f.world.now += 60
        await f.service.tick()
        #expect(f.world.asked == ["https://mac-mini.example.ts.net"])
        // The operator asks: everyone is.
        f.world.asked = []
        await f.service.refresh()
        #expect(f.world.asked.count == 2)
        f.world.asked = []
        f.world.now += TailnetPeerService.notCrowRetry
        await f.service.tick()
        #expect(f.world.asked.count == 2)
        // Back online: asked at once.
        f.world.machines[1].online = false
        await f.service.tick()
        f.world.machines[1].online = true
        f.world.asked = []
        await f.service.tick()
        #expect(f.world.asked.contains("https://web.example.ts.net"))
    }

    @Test func aCrowThatGoesAwayStaysListedAsNotReachable() async {
        let f = Fixture()
        f.world.machines = [.init(id: "nMINI", name: "mac-mini")]
        f.world.answers = ["https://mac-mini.example.ts.net": Self.crow(Self.mini)]
        await f.service.tick()
        // Its crowd restarts: no answer isn't "not a Crow".
        f.world.answers = ["https://mac-mini.example.ts.net": PeerProbe.read(status: 502, body: Data())]
        await f.service.tick()
        var peer = await f.list("peers").first
        #expect(peer?["reachable"] == .bool(false))
        #expect(peer?["online"] == .bool(true))
        #expect(peer?["last_error"] == .string("HTTP 502"))
        // It sleeps.
        f.world.machines[0].online = false
        await f.service.tick()
        peer = await f.list("peers").first
        #expect(peer?["online"] == .bool(false))
        #expect(peer?["label"] == .string("Mac mini"))
        // Its trial is turned off: it says so, and is no longer a peer.
        f.world.machines[0].online = true
        f.world.answers = ["https://mac-mini.example.ts.net": .notCrow]
        await f.service.tick()
        #expect(await f.list("peers").isEmpty)
        // It leaves the tailnet.
        f.world.machines = []
        await f.service.tick()
        #expect(await f.others().isEmpty)
    }

    @Test func aBadReadKeepsTheListAndAStopOfTailscaleEndsIt() async {
        let f = Fixture()
        f.world.machines = [.init(id: "nMINI", name: "mac-mini")]
        f.world.answers = ["https://mac-mini.example.ts.net": Self.crow(Self.mini)]
        await f.service.tick()
        f.world.failure = .failed("tailscale status didn't answer in time")
        await f.service.tick()
        #expect(await f.list("peers").first?["reachable"] == .bool(true))
        #expect(await f.service.snapshot()["tailscale"]?.objectValue?["error"]
            == .string("tailscale status didn't answer in time"))
        f.world.failure = nil
        f.world.running = false
        f.world.asked = []
        await f.service.tick()
        #expect(f.world.asked.isEmpty)
        #expect(await f.list("peers").first?["reachable"] == .bool(false))
        f.world.failure = .notInstalled
        await f.service.tick()
        #expect(await f.list("peers").isEmpty)
        #expect(await f.service.snapshot()["tailscale"]?.objectValue?["state"] == .string("not_installed"))
        // Turned off: nothing is kept.
        f.world.turn(.machinesTailnet, on: false)
        #expect(await f.service.snapshot()["tailscale"]?.objectValue?["state"] == .null)
    }

    @Test func aMachineIDIsListedOnceAndNeverThisMachines() async {
        let f = Fixture()
        f.world.machines = [
            .init(id: "n1", name: "one"), .init(id: "n2", name: "two"), .init(id: "n3", name: "clone"),
        ]
        f.world.answers = [
            "https://one.example.ts.net": Self.crow(Self.mini), "https://two.example.ts.net": Self.crow(Self.mini),
            "https://clone.example.ts.net": Self.crow(f.identity.current().machineID),
        ]
        await f.service.tick()
        #expect(await f.list("peers").isEmpty)
        #expect(await f.others() == [
            "one": "duplicate_machine_id", "two": "duplicate_machine_id", "clone": "this_machine_id",
        ])
        // One of them goes to sleep. That doesn't make the other one right.
        f.world.machines[0].online = false
        await f.service.tick()
        #expect(await f.list("peers").isEmpty)
        // The old entry of a machine added to Tailscale again is removed there.
        f.world.machines.remove(at: 0)
        await f.service.tick()
        #expect(await f.list("peers").map { $0["node"] } == [.string("two")])
    }

    // MARK: Before a credential is sent

    private func found() async -> Fixture {
        let f = Fixture()
        f.world.machines = [.init(id: "nMINI", name: "mac-mini")]
        f.world.answers = ["https://mac-mini.example.ts.net": Self.crow(Self.mini)]
        await f.service.tick()
        f.world.asked = []
        return f
    }

    /// Why no address was given; nil when one was.
    private func refusal(
        _ f: Fixture, _ id: String = TailnetPeerServiceTests.mini, on node: String = "nMINI"
    ) async -> TailnetPeerService.VerifyError? {
        do {
            _ = try await f.service.verifiedAddress(of: id, on: node)
            return nil
        } catch {
            return error as? TailnetPeerService.VerifyError
        }
    }

    @Test func theAddressIsCheckedAgainBeforeItIsGiven() async throws {
        let f = await found()
        #expect(await f.list("peers").first?["node_id"] == .string("nMINI"))
        #expect(try await f.service.verifiedAddress(of: Self.mini.lowercased(), on: "nMINI")
            == "https://mac-mini.example.ts.net")
        #expect(f.world.asked == ["https://mac-mini.example.ts.net"])
        #expect(await refusal(f, "mini") == .unknown)
        #expect(await refusal(f, on: "nOTHER") == .unknown)
        // Renamed in Tailscale: the same machine, at the address it has now.
        f.world.machines[0].name = "studio"
        f.world.answers = ["https://studio.example.ts.net": Self.crow(Self.mini)]
        #expect(try await f.service.verifiedAddress(of: Self.mini, on: "nMINI") == "https://studio.example.ts.net")
    }

    @Test func anAddressAnotherMachineTookIsNotGiven() async {
        // Another Crow answers at the address.
        var f = await found()
        f.world.answers = ["https://mac-mini.example.ts.net": Self.crow(Self.box)]
        #expect(await refusal(f) == .otherMachine)
        // Something that isn't a Crow does.
        f = await found()
        f.world.answers = ["https://mac-mini.example.ts.net": .notCrow]
        #expect(await refusal(f) == .otherMachine)
        // A new tailnet machine has the name, and even claims the same id: it
        // isn't the one that was accepted, and it isn't asked.
        f = await found()
        f.world.machines = [.init(id: "nNEW", name: "mac-mini")]
        #expect(await refusal(f) == .unknown)
        #expect(f.world.asked.isEmpty)
    }

    /// Anyone on the tailnet can read a machine id, and claim it while the
    /// machine it belongs to is asleep.
    @Test func aMachineThatClaimsASleepingOnesIDGetsNothing() async throws {
        let f = await found()
        f.world.machines[0].online = false
        f.world.machines.append(.init(id: "nEVIL", name: "evil"))
        f.world.answers["https://evil.example.ts.net"] = Self.crow(Self.mini)
        await f.service.tick()
        #expect(await refusal(f) == .unreachable("it is offline"))
        #expect(await f.list("peers").isEmpty)
        #expect(await f.others() == ["mac-mini": "duplicate_machine_id", "evil": "duplicate_machine_id"])
        // Nor after a restart of crowd, which knows only the claim.
        let restarted = Fixture()
        restarted.world.machines = f.world.machines
        restarted.world.answers = f.world.answers
        await restarted.service.tick()
        #expect(await restarted.list("peers").map { $0["node_id"] } == [.string("nEVIL")])
        #expect(await refusal(restarted) == .unreachable("it is offline"))
        // Awake, the accepted machine gets its credential whatever others claim.
        f.world.machines[0].online = true
        #expect(try await f.service.verifiedAddress(of: Self.mini, on: "nMINI") == "https://mac-mini.example.ts.net")
    }

    @Test func noAddressWhileItCannotBeChecked() async {
        var f = await found()
        f.world.failure = .failed("tailscale status didn't answer in time")
        #expect(await refusal(f) == .unreachable("tailscale status didn't answer in time"))
        f = await found()
        f.world.machines[0].online = false
        #expect(await refusal(f) == .unreachable("it is offline"))
        f = await found()
        f.world.turn(.machinesTailnet, on: false)
        #expect(await refusal(f) == .off)
    }

    // MARK: This machine's address

    static let served = #"{"TCP":{"443":{"HTTPS":true}},"Web":{"laptop.example.ts.net:443":{"Handlers":{"/":{"Proxy":"http://127.0.0.1:8787"}}}}}"#

    @Test func thisMachinesAddressIsOnlyOneThatReachesCrowd() async {
        let f = Fixture()
        #expect(await f.service.webURL() == nil)
        await f.service.tick()
        #expect(await f.service.snapshot()["this_machine"]?.objectValue?["hint"]?.stringValue?
            .contains("crow tailscale on") == true)
        f.world.serve = Self.served
        await f.service.tick()
        #expect(await f.service.webURL() == "https://laptop.example.ts.net")
        #expect(await f.service.snapshot()["this_machine"]?.objectValue?["hint"] == .null)
        // One bad read doesn't clear it in Corveil; a stopped Tailscale does.
        f.world.failure = .failed("tailscale status didn't answer in time")
        await f.service.tick()
        #expect(await f.service.webURL() == "https://laptop.example.ts.net")
        f.world.failure = nil
        f.world.running = false
        await f.service.tick()
        #expect(await f.service.webURL() == nil)
    }

    @Test func theFirstHeartbeatAfterAStartAlreadyHasTheAddress() async {
        let f = Fixture()
        f.world.serve = Self.served
        #expect(await f.service.webURL() == "https://laptop.example.ts.net")
        #expect(f.world.asked.isEmpty)
    }

    @Test func theHeartbeatSendsTheAddressOnlyWithTheFlagOn() async throws {
        let f = Fixture(on: false)
        f.world.serve = Self.served
        var config = f.world.config
        config.workspaces = [WorkspaceInfo(
            name: "Acme", uploadSessionLogs: true,
            gateway: MachineHeartbeatServiceTests.gateway("https://corveil.example", key: MachineHeartbeatServiceTests.keyA))]
        f.world.config = config
        f.world.turn(.machinesIdentity, on: true)
        let transport = MachineHeartbeatServiceTests.Transport([.status(200, "{}")])
        let heartbeat = MachineHeartbeatService(
            devRoot: "/nonexistent", identity: f.identity, transport: transport,
            loadConfig: { [world = f.world] _ in world.config }, resolveSecret: { _ in nil },
            now: { [world = f.world] in world.now }, agentKinds: { [] }, crowVersion: { "1" },
            webURL: { [service = f.service] in await service.webURL() }, log: { _ in })
        func sent() throws -> [String: Any] {
            let data = try #require(transport.requests.last?.httpBody)
            return try #require(try JSONSerialization.jsonObject(with: data) as? [String: Any])
        }
        await heartbeat.tick()
        #expect(try sent()["web_url"] == nil)
        #expect(f.world.reads == 0)
        f.world.turn(.machinesTailnet, on: true)
        f.world.now += 60
        await heartbeat.tick()
        #expect(transport.requests.count == 2)
        #expect(try sent()["web_url"] as? String == "https://laptop.example.ts.net")
        // Off again: left out, which clears it in Corveil.
        f.world.turn(.machinesTailnet, on: false)
        f.world.now += 60
        await heartbeat.tick()
        #expect(transport.requests.count == 3)
        #expect(try sent()["web_url"] == nil)
    }

    @Test func theRPCChecksItsParamAndNeedsTheService() async throws {
        let f = Fixture()
        f.world.machines = [.init(id: "nMINI", name: "mac-mini")]
        f.world.answers = ["https://mac-mini.example.ts.net": Self.crow(Self.mini)]
        let handler = try #require(makeTailnetPeerHandlers(service: f.service)["machines-peers-get"])
        #expect(try await handler([:])["peers"] == .array([]))
        #expect(try await handler(["refresh": .bool(true)])["peers"]?.arrayValue?.count == 1)
        await #expect(throws: (any Error).self) { try await handler(["refresh": .string("yes")]) }
        let none = try #require(makeTailnetPeerHandlers(service: nil)["machines-peers-get"])
        await #expect(throws: (any Error).self) { try await none([:]) }
        let request = JSONRPCRequest(id: 1, method: "machines-peers-get")
        #expect(RPCWebSocketHandler.localOnlyDenial(for: request, devRoot: "/nonexistent") == nil)
    }
}

/// What goes over the wire to a machine that may be anything.
@Suite("Asking a tailnet machine")
struct PeerProbeTests {
    private func ask(_ url: String) async -> PeerProbe.Answer {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [FakePeer.self]
        return await PeerProbe.ask(url, configuration: configuration)
    }

    @Test func theQuestionCarriesNothingAboutThisMachine() async throws {
        #expect(await ask("https://crow.example.ts.net") == TailnetPeerServiceTests.crow(TailnetPeerServiceTests.mini))
        let request = try #require(PeerProbe.request(webURL: "https://crow.example.ts.net"))
        #expect(request.url?.absoluteString == "https://crow.example.ts.net/.well-known/crow/machine")
        #expect(request.httpMethod == "GET" && request.httpBody == nil)
        #expect(request.allHTTPHeaderFields == ["Accept": "application/json", "User-Agent": "crow"])
    }

    @Test func aRedirectIsNotFollowed() async {
        #expect(await ask("https://away.example.ts.net") == .notCrow)
        #expect(!FakePeer.asked.contains("elsewhere.example.com"))
    }

    @Test func otherAnswersAreTold() async {
        #expect(await ask("https://long.example.ts.net") == .notCrow)
        #expect(await ask("https://page.example.ts.net") == .notCrow)
        #expect(await ask("https://missing.example.ts.net") == .notCrow)
        #expect(await ask("https://restarting.example.ts.net") == .noAnswer("HTTP 502"))
        #expect(await ask("https://down.example.ts.net") == .noAnswer("could not connect"))
        #expect(await ask("http://crow.example.ts.net") == .noAnswer("not an https address"))
    }
}

private final class FakePeer: URLProtocol, @unchecked Sendable {
    private static let lock = NSLock()
    nonisolated(unsafe) private static var _asked: [String] = []
    static var asked: [String] { lock.withLock { _asked } }
    static let descriptor =
        #"{"version":1,"machine_id":"\#(TailnetPeerServiceTests.mini)","label":"Mac mini","build":"1.2.3+abc1234","protocol":1}"#

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func stopLoading() {}
    override func startLoading() {
        let url = request.url!
        Self.lock.withLock { Self._asked.append(url.host ?? "") }
        func answer(_ status: Int, _ body: String) {
            let response = HTTPURLResponse(url: url, statusCode: status, httpVersion: nil, headerFields: [:])!
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: Data(body.utf8))
            client?.urlProtocolDidFinishLoading(self)
        }
        switch url.host {
        case "away.example.ts.net":
            let to = "https://elsewhere.example.com/.well-known/crow/machine"
            let response = HTTPURLResponse(url: url, statusCode: 302, httpVersion: nil, headerFields: ["Location": to])!
            client?.urlProtocol(self, wasRedirectedTo: URLRequest(url: URL(string: to)!), redirectResponse: response)
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            client?.urlProtocolDidFinishLoading(self)
        case "long.example.ts.net": answer(200, Self.descriptor + String(repeating: " ", count: CrowPeerDescriptor.maxBytes))
        case "page.example.ts.net": answer(200, "<!doctype html><title>Something else</title>")
        case "missing.example.ts.net": answer(404, Self.descriptor)
        case "restarting.example.ts.net": answer(502, "")
        case "down.example.ts.net": client?.urlProtocol(self, didFailWithError: URLError(.cannotConnectToHost))
        default: answer(200, Self.descriptor)
        }
    }
}

/// `GET /.well-known/crow/machine`, behind the real auth middleware.
@Suite("This machine's public descriptor")
struct MachineDescriptorRouteTests {
    private func app(flagOn: Bool, password: String? = nil) throws -> (some ApplicationProtocol, String) {
        let dir = (NSTemporaryDirectory() as NSString).appendingPathComponent("crowd-descriptor-\(UUID().uuidString)")
        try FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
        var config = AppConfig()
        if flagOn { try ExperimentFlags.startTrial(.machinesTailnet, now: Date(), in: &config) }
        if let password { config.webAuth = PasswordHash.make(password: password, iterations: 1) }
        try ConfigStore.saveConfig(config, devRoot: dir)
        let identity = MachineIdentityStore(
            url: URL(fileURLWithPath: dir).appendingPathComponent("machine.json"),
            platformUUID: { "TEST-PLATFORM-UUID" }, log: { _ in })
        try identity.setLabel("Mac mini (reviews)")
        let router = Router(context: CrowHTTPContext.self)
        router.add(middleware: WebAuthMiddleware<CrowHTTPContext>(sessions: SessionStore(), devRoot: dir, webDir: nil))
        MachineDescriptorRoute.mount(on: router, devRoot: dir, identity: identity, build: { "1.2.3+abc1234" })
        router.get("/auth/check") { _, _ in Response(status: .noContent) }
        return (Application(router: router, configuration: .init(address: .hostname("127.0.0.1", port: 0))),
                identity.current().machineID)
    }

    /// As `tailscale serve` forwards a request from another tailnet machine.
    private static let proxied: HTTPFields = [
        HTTPField.Name("x-forwarded-for")!: "100.64.0.7",
        HTTPField.Name("x-forwarded-proto")!: "https",
        HTTPField.Name("x-forwarded-host")!: "mac-mini.example.ts.net",
    ]

    @Test(arguments: [nil, "a web password"])
    func answersAnotherCrowWithNoSignIn(password: String?) async throws {
        let (app, id) = try app(flagOn: true, password: password)
        try await app.test(.live) { client in
            try await client.execute(uri: CrowPeerDescriptor.path, method: .get, headers: Self.proxied) { response in
                #expect(response.status == .ok)
                #expect(response.headers[.accessControlAllowOrigin] == nil)
                let found = CrowPeerDescriptor.parse(Data(response.body.readableBytesView))
                #expect(found == CrowPeerDescriptor(machineID: id, label: "Mac mini (reviews)", build: "1.2.3+abc1234"))
            }
            // Nothing else opened with it.
            try await client.execute(uri: "/auth/check", method: .get, headers: Self.proxied) { response in
                #expect(response.status == (password == nil ? .forbidden : .unauthorized))
            }
        }
    }

    /// The Tailscale switch checks its address this way (ADR 0056) with the
    /// trial off. Only while crowd asks, and only with the value it sent.
    @Test func offItStillAnswersCrowdItself() async throws {
        let (app, id) = try app(flagOn: false)
        try await app.test(.live) { client in
            let port = try #require(client.port)
            func status(_ value: String) async throws -> HTTPResponse.Status {
                var headers = Self.proxied
                headers[SelfCheck.header] = value
                return try await client.execute(uri: CrowPeerDescriptor.path, method: .get, headers: headers) { $0.status }
            }
            #expect(try await status("") == .notFound)
            #expect(try await status(UUID().uuidString) == .notFound)
            // The address is HTTPS; a stub carries each question to the live app.
            let configuration = URLSessionConfiguration.ephemeral
            SelfCheckStub.port.withLockedValue { $0 = port }
            configuration.protocolClasses = [SelfCheckStub.self]
            let answer = await SelfCheck.shared.ask(
                "https://laptop.example.ts.net:8443", configuration: configuration)
            guard case .crow(let found) = answer else {
                Issue.record("crowd didn't recognise itself: \(answer)")
                return
            }
            #expect(found.machineID == id)
            // The value is spent.
            let used = try #require(SelfCheckStub.value.withLockedValue { $0 })
            #expect(try await status(used) == .notFound)
        }
    }

    @Test func offItIsNotThere() async throws {
        try await app(flagOn: false).0.test(.live) { client in
            for headers in [Self.proxied, [:]] {
                try await client.execute(uri: CrowPeerDescriptor.path, method: .get, headers: headers) {
                    #expect($0.status == .notFound)
                }
            }
        }
    }

    @Test func thePublicInternetAndDirectPeersGetNothing() async throws {
        let app = try app(flagOn: true).0
        try await app.test(.live) { client in
            var funnel = Self.proxied
            funnel[MachineDescriptorRoute.funnelHeader] = "?1"
            try await client.execute(uri: CrowPeerDescriptor.path, method: .get, headers: funnel) {
                #expect($0.status == .notFound)
            }
        }
        // The in-process client has no loopback address, like a direct peer.
        try await app.test(.router) { client in
            try await client.execute(uri: CrowPeerDescriptor.path, method: .get) { #expect($0.status == .notFound) }
        }
    }
}

/// Passes a question for an https tailnet address on to the app under test, as
/// `tailscale serve` does.
private final class SelfCheckStub: URLProtocol, @unchecked Sendable {
    static let port = NIOLockedValueBox<Int>(0)
    static let value = NIOLockedValueBox<String?>(nil)

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func stopLoading() {}
    override func startLoading() {
        Self.value.withLockedValue { $0 = request.value(forHTTPHeaderField: SelfCheck.header.rawName) }
        var inner = URLRequest(url: URL(string: "http://localhost:\(Self.port.withLockedValue { $0 })\(CrowPeerDescriptor.path)")!)
        inner.allHTTPHeaderFields = request.allHTTPHeaderFields
        inner.setValue("100.64.0.7", forHTTPHeaderField: "X-Forwarded-For")
        inner.setValue("https", forHTTPHeaderField: "X-Forwarded-Proto")
        URLSession(configuration: .ephemeral).dataTask(with: inner) { [self] data, response, error in
            guard let data, let response else {
                client?.urlProtocol(self, didFailWithError: error ?? URLError(.unknown))
                return
            }
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: data)
            client?.urlProtocolDidFinishLoading(self)
        }.resume()
    }
}
