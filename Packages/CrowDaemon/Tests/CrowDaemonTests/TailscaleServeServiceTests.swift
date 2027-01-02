import CrowCore
import CrowEngine
import CrowIPC
import CrowPersistence
import Foundation
import Testing
@testable import CrowDaemon

/// ADR 0056: the Tailscale switch. Tailscale is a fake that keeps its own serve
/// config, the address answers what the test says, and the clock is the test's.
/// Nothing runs `tailscale` or reaches the network.
@Suite("The Tailscale switch")
struct TailscaleServeServiceTests {
    typealias Service = TailscaleServeService

    final class World: @unchecked Sendable {
        private let lock = NSLock()
        private func locked<T>(_ body: () -> T) -> T { lock.withLock(body) }

        // What Tailscale has: port → path → target, all over HTTPS.
        private var _name = "laptop"
        private var _tailnet = "example.ts.net"
        private var _nodeID = "nSELF"
        private var _others: [String: [Int: [String: String]]] = [:]
        private var _sites: [Int: [String: String]] = [:]
        private var _host: [Int: String] = [:]
        private var _funnel: Set<Int> = []
        private var _state = "Running"
        private var _https: Bool? = true
        private var _failure: TailscaleCLI.Failure?
        private var _serveText: String?
        private var _change: TailscaleCLI.Change = .done
        private var _takesEffect = true
        private var _listeners: Set<Int> = []
        private var _answer: PeerProbe.Answer?
        private var _now = Date(timeIntervalSince1970: 1_798_800_000)
        private var _commands: [String] = []
        private var _reads = 0
        private var _asked: [String] = []

        var name: String { get { locked { _name } } set { locked { _name = newValue } } }
        var tailnet: String { get { locked { _tailnet } } set { locked { _tailnet = newValue } } }
        var sites: [Int: [String: String]] { get { locked { _sites } } set { locked { _sites = newValue } } }
        var funnel: Set<Int> { get { locked { _funnel } } set { locked { _funnel = newValue } } }
        var state: String { get { locked { _state } } set { locked { _state = newValue } } }
        var https: Bool? { get { locked { _https } } set { locked { _https = newValue } } }
        var failure: TailscaleCLI.Failure? { get { locked { _failure } } set { locked { _failure = newValue } } }
        /// In place of the serve status JSON.
        var serveText: String? { get { locked { _serveText } } set { locked { _serveText = newValue } } }
        /// How the next changes end, and whether they do anything.
        var change: TailscaleCLI.Change { get { locked { _change } } set { locked { _change = newValue } } }
        var takesEffect: Bool { get { locked { _takesEffect } } set { locked { _takesEffect = newValue } } }
        /// Ports an app listens on by itself.
        var listeners: Set<Int> { get { locked { _listeners } } set { locked { _listeners = newValue } } }
        /// Nil: what Tailscale routes to crowd reaches crowd.
        var answer: PeerProbe.Answer? { get { locked { _answer } } set { locked { _answer = newValue } } }
        var now: Date { get { locked { _now } } set { locked { _now = newValue } } }
        var commands: [String] { get { locked { _commands } } set { locked { _commands = newValue } } }
        var reads: Int { get { locked { _reads } } set { locked { _reads = newValue } } }
        var asked: [String] { get { locked { _asked } } set { locked { _asked = newValue } } }

        func status() -> Result<Data, TailscaleCLI.Failure> {
            locked {
                _reads += 1
                if let _failure { return .failure(_failure) }
                var own: [String: Any] = [
                    "ID": _nodeID, "DNSName": "\(_name).\(_tailnet).", "OS": "macOS", "Online": true, "UserID": 1,
                    "TailscaleIPs": ["100.64.0.7", "fd7a::7"],
                ]
                if let _https { own["CapMap"] = _https ? ["https": NSNull()] : ["ssh": NSNull()] }
                return .success(try! JSONSerialization.data(withJSONObject: ["BackendState": _state, "Self": own]))
            }
        }

        func serve() -> Result<Data, TailscaleCLI.Failure> {
            locked {
                if let _failure { return .failure(_failure) }
                if let _serveText { return .success(Data(_serveText.utf8)) }
                var tcp: [String: Any] = [:], web: [String: Any] = [:], funnel: [String: Any] = [:]
                for (port, handlers) in _sites {
                    let site = "\(_host[port] ?? _name).\(_tailnet):\(port)"
                    tcp[String(port)] = ["HTTPS": true]
                    web[site] = ["Handlers": handlers.mapValues { ["Proxy": $0] }]
                    if _funnel.contains(port) { funnel[site] = true }
                }
                return .success(try! JSONSerialization.data(
                    withJSONObject: ["TCP": tcp, "Web": web, "AllowFunnel": funnel]))
            }
        }

        func serveOn(_ port: Int, _ target: String) -> TailscaleCLI.Change {
            locked {
                _commands.append("on \(port) \(target)")
                if _takesEffect {
                    _sites[port, default: [:]]["/"] = target
                    _host[port] = _name
                    // As the real command does.
                    _funnel.remove(port)
                }
                return _change
            }
        }

        func serveOff(_ port: Int) -> TailscaleCLI.Change {
            locked {
                _commands.append("off \(port)")
                if _takesEffect {
                    _sites[port]?["/"] = nil
                    if _sites[port]?.isEmpty == true { _sites[port] = nil }
                }
                return _change
            }
        }

        /// The operator signs in to another account. Tailscale keeps what the
        /// machine serves apart for each.
        func move(to tailnet: String) {
            locked {
                _others[_tailnet] = _sites
                _sites = _others[tailnet] ?? [:]
                (_tailnet, _nodeID) = (tailnet, "n-\(tailnet)")
            }
        }

        /// The machine gets another name; what was served stays under the old.
        func rename(_ name: String) {
            locked {
                for port in _sites.keys { _host[port] = _host[port] ?? _name }
                _name = name
            }
        }

        func ask(_ url: String, crowdPort: Int, id: String) -> PeerProbe.Answer {
            locked {
                _asked.append(url)
                if let _answer { return _answer }
                let port = URLComponents(string: url)?.port ?? 443
                guard url.hasPrefix("https://\(_host[port] ?? _name).\(_tailnet)") else { return .noAnswer("host not found") }
                guard let root = _sites[port]?["/"] else { return .noAnswer("could not connect") }
                return root == "http://127.0.0.1:\(crowdPort)"
                    ? .crow(CrowPeerDescriptor(machineID: id, label: "laptop", build: "1.2.3+abc1234")) : .notCrow
            }
        }
    }

    struct Fixture {
        let world: World
        let devRoot: String
        let service: Service
        let identity: MachineIdentityStore

        init(password: Bool = true, host: String = "127.0.0.1", port: Int = 8787, after other: Fixture? = nil) throws {
            let world = other?.world ?? World()
            self.world = world
            devRoot = try other?.devRoot ?? {
                let dir = (NSTemporaryDirectory() as NSString).appendingPathComponent("crowd-tailscale-\(UUID().uuidString)")
                try FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
                var config = AppConfig()
                if password { config.webAuth = PasswordHash.make(password: "a web password", iterations: 1) }
                try ConfigStore.saveConfig(config, devRoot: dir)
                return dir
            }()
            let identity = MachineIdentityStore(
                url: URL(fileURLWithPath: devRoot).appendingPathComponent("machine.json"),
                platformUUID: { "TEST-PLATFORM-UUID" }, log: { _ in })
            self.identity = identity
            let id = identity.current().machineID
            service = Service(
                devRoot: devRoot, httpHost: host, httpPort: port, identity: identity,
                tailscale: TailscaleCLI(
                    status: { world.status() }, serveStatus: { world.serve() },
                    serveOn: { world.serveOn($0, $1) }, serveOff: { world.serveOff($0) }),
                ask: { world.ask($0, crowdPort: port, id: id) },
                isListening: { _, port in world.listeners.contains(port) },
                now: { world.now }, log: { _ in })
        }

        var saved: TailscaleServeSettings? { identity.current().tailscale }

        func setPassword(_ on: Bool) throws {
            var config = try #require(ConfigStore.loadConfig(devRoot: devRoot))
            config.webAuth = on ? PasswordHash.make(password: "a web password", iterations: 1) : nil
            try ConfigStore.saveConfig(config, devRoot: devRoot)
        }

        func text(_ key: String) async -> String? { await service.snapshot()[key]?.stringValue }
        func state() async -> String? { await text("state") }
        func reason() async -> String? { await text("reason") }
        func url() async -> String? { await text("url") }
    }

    static let target = "http://127.0.0.1:8787"

    /// The record of a switch with crowd's route on `example.ts.net`.
    static func record(enabled: Bool = true, port: Int = 443, crowdPort: Int = 8787) -> TailscaleServeSettings {
        let here = TailscaleServeSettings.Tailnet(name: "example.ts.net", nodeID: "nSELF")
        return TailscaleServeSettings(
            enabled: enabled, tailnet: enabled ? here : nil,
            routes: [.init(tailnet: here, port: port, crowdPort: crowdPort)])
    }

    // MARK: Turning on

    @Test func turnsOnChecksTheAddressAndRemembersItsRoute() async throws {
        let f = try Fixture()
        try await f.service.set(enabled: true)
        #expect(f.world.commands == ["on 443 \(Self.target)"])
        #expect(f.world.asked == ["https://laptop.example.ts.net"])
        #expect(await f.state() == "ok")
        #expect(await f.url() == "https://laptop.example.ts.net")
        #expect(await f.service.snapshot()["port_note"] == .null)
        #expect(await f.service.checkedURL() == "https://laptop.example.ts.net")
        #expect(f.saved == Self.record())
    }

    @Test func refusesWithNoWebPassword() async throws {
        let f = try Fixture(password: false)
        await #expect(throws: (any Error).self) { try await f.service.set(enabled: true) }
        #expect(f.saved == nil)
        // Nor does a machine.json edited by hand get past it.
        try f.identity.updateTailscale { $0.enabled = true }
        await f.service.tick()
        #expect(await f.reason() == "no_password")
        #expect(f.world.commands.isEmpty)
    }

    @Test func whileOffNothingRuns() async throws {
        let f = try Fixture()
        for _ in 0..<3 { await f.service.tick() }
        #expect(f.world.reads == 0 && f.world.asked.isEmpty && f.world.commands.isEmpty)
        #expect(await f.state() == "off")
    }

    // MARK: Other apps' ports

    @Test func takesAnotherPortWhenAnAppHas443AndSaysWhatThatMeans() async throws {
        for path in ["/", "/grafana"] {
            let f = try Fixture()
            f.world.sites = [443: [path: "http://127.0.0.1:3000"]]
            try await f.service.set(enabled: true)
            #expect(f.world.commands == ["on 8443 \(Self.target)"], "\(path)")
            #expect(f.world.sites[443] == [path: "http://127.0.0.1:3000"])
            #expect(await f.url() == "https://laptop.example.ts.net:8443")
            #expect(await f.text("port_note")?.contains("443, the only port other Crows look on") == true)
            #expect(await f.text("port_note")?.contains("sends Crow's sign-in cookie to the app on any other port") == true)
        }
    }

    /// Such as a web server bound to every address: a route on its port would
    /// take its visitors, and `tailscale serve status` doesn't show it.
    @Test func leavesAPortAnAppListensOnByItself() async throws {
        let f = try Fixture()
        f.world.listeners = [443, 8443]
        try await f.service.set(enabled: true)
        #expect(f.world.commands == ["on 9443 \(Self.target)"])
    }

    @Test func givesUpWhenEveryPortIsTaken() async throws {
        let f = try Fixture()
        f.world.sites = Dictionary(uniqueKeysWithValues: Service.ports.map { ($0, ["/": "http://127.0.0.1:3000"]) })
        try await f.service.set(enabled: true)
        #expect(f.world.commands.isEmpty)
        #expect(await f.reason() == "no_free_port")
        // It is free later: crowd takes it by itself.
        f.world.sites[443] = nil
        await f.service.tick()
        #expect(await f.state() == "ok")
    }

    @Test func aPortFunnelOpensIsNeverUsed() async throws {
        let f = try Fixture()
        f.world.sites = [443: ["/": Self.target]]
        f.world.funnel = [443]
        try await f.service.set(enabled: true)
        #expect(f.world.commands == ["on 8443 \(Self.target)"])
        #expect(f.world.funnel == [443])
    }

    @Test func keepsAnAddressSetUpByHand() async throws {
        let f = try Fixture()
        f.world.sites = [8443: ["/": Self.target]]
        await f.service.refresh()
        #expect(await f.state() == "off")
        #expect(await f.url() == "https://laptop.example.ts.net:8443")
        try await f.service.set(enabled: true)
        #expect(f.world.commands.isEmpty)
        #expect(await f.state() == "ok")
        #expect(f.saved == Self.record(port: 8443))
    }

    /// crowd doesn't put its root beside another app. When one is there
    /// already, or comes later, the operator is told: its pages share Crow's
    /// origin.
    @Test func anAppOnCrowsOwnAddressIsTold() async throws {
        let f = try Fixture()
        f.world.sites = [443: ["/": Self.target, "/grafana": "http://127.0.0.1:3000", "/again": Self.target]]
        await f.service.refresh()
        #expect(await f.text("shared_note")?.contains("https://laptop.example.ts.net/grafana. Its pages") == true)
        try await f.service.set(enabled: true)
        #expect(await f.state() == "ok" && f.world.commands.isEmpty)
        #expect(await f.text("shared_note")?.contains("they can do in Crow what you can") == true)
        f.world.sites[443]?["/grafana"] = nil
        await f.service.refresh()
        #expect(await f.service.snapshot()["shared_note"] == .null)
    }

    // MARK: Before it can work

    @Test func saysWhatIsMissingAndStartsByItselfOnceItIsThere() async throws {
        let f = try Fixture()
        f.world.failure = .notInstalled
        try await f.service.set(enabled: true)
        #expect(await f.reason() == "not_installed")
        (f.world.failure, f.world.state) = (nil, "NeedsLogin")
        await f.service.tick()
        #expect(await f.reason() == "not_connected")
        (f.world.state, f.world.https) = ("Running", false)
        await f.service.tick()
        #expect(await f.reason() == "https_off")
        #expect(await f.text("fix") == "https://login.tailscale.com/admin/dns")
        f.world.serveText = "client version mismatch"
        f.world.https = true
        await f.service.tick()
        #expect(await f.reason() == "tailscale_failed")
        // Nothing was tried until all of it was known.
        #expect(f.world.commands.isEmpty)
        f.world.serveText = nil
        await f.service.tick()
        #expect(await f.state() == "ok")
    }

    /// An older Tailscale doesn't say whether HTTPS is on.
    @Test func triesWhenHTTPSIsNotKnown() async throws {
        let f = try Fixture()
        f.world.https = nil
        try await f.service.set(enabled: true)
        #expect(await f.state() == "ok")
    }

    @Test func whatTailscaleHasCountsNotHowTheCommandEnded() async throws {
        // It ended well and did nothing, as with HTTPS off on the tailnet.
        let nothing = try Fixture()
        nothing.world.takesEffect = false
        try await nothing.service.set(enabled: true)
        #expect(await nothing.reason() == "tailscale_failed")
        #expect(await nothing.text("fix") == "tailscale serve --bg --https=443 \(Self.target)")
        // It was stopped after it did it.
        let late = try Fixture()
        late.world.change = .failed("tailscale serve didn't answer in time")
        try await late.service.set(enabled: true)
        #expect(await late.state() == "ok")
        // Linux, with no operator set.
        let denied = try Fixture()
        (denied.world.change, denied.world.takesEffect) = (.notPermitted, false)
        try await denied.service.set(enabled: true)
        #expect(await denied.reason() == "not_permitted")
        #expect(await denied.text("fix")?.contains("--operator") == true)
    }

    @Test func crowdMustBeWhereServeCanSend() async throws {
        let lan = try Fixture(host: "192.0.2.10")
        try await lan.service.set(enabled: true)
        #expect(await lan.reason() == "not_loopback")
        #expect(lan.world.commands.isEmpty)
        let all = try Fixture(host: "0.0.0.0")
        try await all.service.set(enabled: true)
        #expect(all.world.commands == ["on 443 \(Self.target)"])
    }

    // MARK: Checking

    @Test func aNewAddressGetsTimeForItsCertificate() async throws {
        let f = try Fixture()
        f.world.answer = .noAnswer("TLS failed")
        try await f.service.set(enabled: true)
        #expect(await f.state() == "checking")
        #expect(await f.service.checkedURL() == nil)
        f.world.reads = 0
        // Asked every 5 s, with Tailscale read only now and then.
        for _ in 0..<Service.earlyChecksPerRead { #expect(await f.service.tick() == Service.soonInterval) }
        #expect(f.world.reads == 0)
        f.world.now += Service.settleTime
        await f.service.tick()
        #expect(f.world.reads == 1)
        #expect(await f.state() == "problem")
        #expect(await f.reason() == "no_answer")
        f.world.answer = nil
        #expect(await f.service.tick() == Service.interval)
        #expect(await f.state() == "ok")
        // The route was right all along.
        #expect(f.world.commands.count == 1)
    }

    @Test func anotherCrowAtTheAddressIsNotThisOne() async throws {
        for answer in [PeerProbe.Answer.notCrow, .crow(CrowPeerDescriptor(
            machineID: "BBBB0000-0000-4000-8000-0000000000B1", label: "Mac mini", build: "1.2.3+abc1234"))] {
            let f = try Fixture()
            f.world.answer = answer
            try await f.service.set(enabled: true)
            #expect(await f.reason() == "wrong_answer")
            #expect(await f.service.checkedURL() == nil)
        }
    }

    @Test func aWorkingAddressIsOnlyOpened() async throws {
        let f = try Fixture()
        try await f.service.set(enabled: true)
        f.world.reads = 0
        for _ in 0..<Service.goodChecksPerRead { await f.service.tick() }
        #expect(f.world.reads == 0)
        // Then Tailscale is read once, in case Funnel was turned on.
        f.world.funnel = [443]
        await f.service.tick()
        #expect(f.world.reads == 1)
        #expect(await f.reason() == "funnel")
        #expect(f.world.funnel == [443])
        #expect(f.world.commands.count == 1)
    }

    @Test func oneBadReadDoesNotMakeAWorkingAddressAProblem() async throws {
        let f = try Fixture()
        try await f.service.set(enabled: true)
        f.world.failure = .failed("tailscale status didn't answer in time")
        await f.service.refresh()
        #expect(await f.state() == "ok")
        f.world.answer = .noAnswer("timed out")
        await f.service.refresh()
        #expect(await f.reason() == "tailscale_failed")
    }

    // MARK: Repairing

    @Test func setsItsRouteUpAgainWhenItIsGone() async throws {
        let f = try Fixture()
        try await f.service.set(enabled: true)
        f.world.sites = [:]
        await f.service.tick()
        #expect(f.world.commands.count == 2)
        #expect(await f.state() == "ok")
    }

    @Test func followsANewMachineName() async throws {
        let f = try Fixture()
        try await f.service.set(enabled: true)
        f.world.rename("desk")
        await f.service.refresh()
        #expect(f.world.commands.count == 2)
        #expect(await f.url() == "https://desk.example.ts.net")
        #expect(await f.state() == "ok")
    }

    @Test func movesItsRouteWithCrowdsPort() async throws {
        let f = try Fixture()
        try await f.service.set(enabled: true)
        // crowd starts again, on another port.
        let next = try Fixture(port: 9000, after: f)
        await next.service.tick()
        #expect(f.world.commands.last == "on 443 http://127.0.0.1:9000")
        #expect(await next.state() == "ok")
        #expect(next.saved == Self.record(crowdPort: 9000))
    }

    @Test func aFailedMoveStillKnowsItsOldRoute() async throws {
        let f = try Fixture()
        try await f.service.set(enabled: true)
        let next = try Fixture(port: 9000, after: f)
        (f.world.change, f.world.takesEffect) = (.failed("tailscale serve failed (exit code 1)"), false)
        for _ in 0..<2 { await next.service.tick() }
        #expect(await next.reason() == "tailscale_failed")
        (f.world.change, f.world.takesEffect) = (.done, true)
        await next.service.tick()
        #expect(await next.state() == "ok")
        #expect(f.world.sites == [443: ["/": "http://127.0.0.1:9000"]])
        #expect(next.saved == Self.record(crowdPort: 9000))
    }

    @Test func aPortAnAppTookMeanwhileIsLeftToIt() async throws {
        let f = try Fixture()
        try await f.service.set(enabled: true)
        f.world.sites = [443: ["/": "http://127.0.0.1:3000"]]
        for _ in 0..<3 { await f.service.tick() }
        #expect(await f.reason() == "port_taken")
        #expect(f.world.commands.count == 1)
        // Off takes nothing of the other app's, and on finds another port.
        try await f.service.set(enabled: false)
        #expect(f.world.commands.count == 1)
        #expect(f.saved == nil)
        try await f.service.set(enabled: true)
        #expect(await f.url() == "https://laptop.example.ts.net:8443")
        #expect(f.world.sites[443] == ["/": "http://127.0.0.1:3000"])
    }

    // MARK: Turning off

    @Test func offTakesOnlyCrowdsRouteAway() async throws {
        let f = try Fixture()
        f.world.sites = [8443: ["/": "http://127.0.0.1:3000"]]
        try await f.service.set(enabled: true)
        f.world.sites[443]?["/grafana"] = "http://127.0.0.1:3000"
        try await f.service.set(enabled: false)
        #expect(f.world.commands.last == "off 443")
        #expect(f.world.sites == [443: ["/grafana": "http://127.0.0.1:3000"], 8443: ["/": "http://127.0.0.1:3000"]])
        #expect(await f.state() == "off")
        #expect(f.saved == nil)
    }

    @Test func offIsTriedAgainUntilTheRouteIsGone() async throws {
        let f = try Fixture()
        try await f.service.set(enabled: true)
        (f.world.change, f.world.takesEffect) = (.failed("tailscale serve failed (exit code 1)"), false)
        try await f.service.set(enabled: false)
        #expect(await f.state() == "removing")
        #expect(f.saved == Self.record(enabled: false))
        // Also by the crowd that starts next.
        (f.world.change, f.world.takesEffect) = (.done, true)
        let next = try Fixture(after: f)
        await next.service.tick()
        #expect(await next.state() == "off")
        #expect(f.world.sites.isEmpty)
        #expect(next.saved == nil)
    }

    @Test func theAddressGoesWithThePasswordAndComesBackWithOne() async throws {
        let f = try Fixture()
        try await f.service.set(enabled: true)
        try f.setPassword(false)
        await f.service.tick()
        #expect(f.world.sites.isEmpty)
        #expect(await f.reason() == "no_password")
        #expect(await f.service.checkedURL() == nil)
        try f.setPassword(true)
        await f.service.tick()
        #expect(await f.state() == "ok")
    }

    /// The route outlives crowd, so a restart finds it and changes nothing.
    @Test func aRestartFindsItsRoute() async throws {
        let f = try Fixture()
        try await f.service.set(enabled: true)
        let next = try Fixture(after: f)
        await next.service.tick()
        #expect(await next.state() == "ok")
        #expect(f.world.commands.count == 1)
    }

    // MARK: Another tailnet

    @Test func onAnotherTailnetNothingIsSetUp() async throws {
        let f = try Fixture()
        try await f.service.set(enabled: true)
        f.world.move(to: "work.ts.net")
        for _ in 0..<2 { await f.service.tick() }
        #expect(f.world.commands.count == 1 && f.world.sites.isEmpty)
        #expect(await f.reason() == "other_tailnet")
        #expect(await f.text("message")?.contains("turned on for example.ts.net, and this machine is on work.ts.net") == true)
        #expect(await f.service.checkedURL() == nil)
        // Also for the crowd that starts there.
        let next = try Fixture(after: f)
        await next.service.tick()
        #expect(await next.reason() == "other_tailnet")
        // Back, the address is as it was.
        f.world.move(to: "example.ts.net")
        await next.service.tick()
        #expect(await next.state() == "ok")
        #expect(f.world.commands.count == 1)
    }

    @Test(arguments: [true, false])
    func aRouteOnAnotherTailnetIsRememberedUntilItIsGone(byPassword: Bool) async throws {
        let f = try Fixture()
        try await f.service.set(enabled: true)
        f.world.move(to: "work.ts.net")
        if byPassword {
            try f.setPassword(false)
            await f.service.tick()
            #expect(await f.reason() == "no_password")
        } else {
            try await f.service.set(enabled: false)
            #expect(await f.state() == "off")
        }
        #expect(await f.text("message")?.contains("Crow's address on example.ts.net is still set up there") == true)
        #expect(f.saved?.routes == Self.record().routes)
        #expect(f.world.commands.count == 1)
        f.world.move(to: "example.ts.net")
        await f.service.tick()
        #expect(f.world.commands.last == "off 443" && f.world.sites.isEmpty)
        #expect(f.saved?.routes ?? [] == [])
        #expect(await f.text("message")?.contains("still set up") == false)
    }

    @Test func turnedOnAgainItMovesToTheTailnetItIsOn() async throws {
        let f = try Fixture()
        try await f.service.set(enabled: true)
        f.world.move(to: "work.ts.net")
        try await f.service.set(enabled: false)
        try await f.service.set(enabled: true)
        #expect(await f.url() == "https://laptop.work.ts.net")
        #expect(await f.state() == "ok")
        // The first tailnet's route goes when the machine is there again.
        f.world.move(to: "example.ts.net")
        await f.service.tick()
        #expect(f.world.sites.isEmpty)
        #expect(await f.reason() == "other_tailnet")
        #expect(f.saved?.routes.map(\.tailnet.name) == ["work.ts.net"])
    }

    /// An admin can rename a tailnet, often just before turning HTTPS on.
    @Test func aRenamedTailnetIsTheSameOne() async throws {
        let f = try Fixture()
        try await f.service.set(enabled: true)
        f.world.tailnet = "renamed.ts.net"
        await f.service.refresh()
        #expect(await f.state() == "ok")
        #expect(await f.url() == "https://laptop.renamed.ts.net")
        #expect(f.saved?.tailnet?.name == "renamed.ts.net" && f.saved?.routes.count == 1)
    }

    @Test func withTailscaleOffTheFirstTailnetIsTheOne() async throws {
        let f = try Fixture()
        f.world.state = "Stopped"
        try await f.service.set(enabled: true)
        #expect(f.saved == TailscaleServeSettings(enabled: true))
        f.world.state = "Running"
        await f.service.tick()
        #expect(f.saved == Self.record())
        f.world.move(to: "work.ts.net")
        await f.service.tick()
        #expect(await f.reason() == "other_tailnet")
    }

    // MARK: The RPCs

    @Test func theRPCsCheckTheirParamsAndNeedTheService() async throws {
        let f = try Fixture()
        func call(_ method: String, _ params: [String: JSONValue], service: Service?) async -> JSONRPCResponse {
            await CommandRouter(handlers: makeTailscaleServeHandlers(service: service))
                .handle(request: JSONRPCRequest(id: 1, method: method, params: params))
        }
        #expect(await call("tailscale-serve-get", [:], service: nil).error != nil)
        #expect(await call("tailscale-serve-get", ["refresh": .string("yes")], service: f.service).error != nil)
        #expect(await call("tailscale-serve-set", [:], service: f.service).error != nil)
        #expect(await call("tailscale-serve-set", ["enabled": .string("true")], service: f.service).error != nil)
        let on = await call("tailscale-serve-set", ["enabled": .bool(true)], service: f.service)
        #expect(on.result?["enabled"] == .bool(true))
        #expect(on.result?["state"] == .string("ok"))
        #expect(on.result?["port"] == .int(443))
        let bare = try Fixture(password: false)
        let refused = await call("tailscale-serve-set", ["enabled": .bool(true)], service: bare.service)
        #expect(refused.error?.message.contains("Set a web password first") == true)
    }

    @Test func aListenerIsSeenAndAClosedPortIsNot() async throws {
        let server = try #require(LoopbackListener())
        #expect(await Service.accepts("127.0.0.1", server.port))
        server.close()
        #expect(await !Service.accepts("127.0.0.1", server.port))
    }
}

/// A TCP port that takes connections, on a free loopback port.
private final class LoopbackListener {
    let port: Int
    private let fd: Int32

    init?() {
        #if canImport(Darwin)
        let kind = SOCK_STREAM
        #else
        let kind = Int32(SOCK_STREAM.rawValue)
        #endif
        let fd = socket(AF_INET, kind, 0)
        self.fd = fd
        var address = sockaddr_in()
        address.sin_family = sa_family_t(AF_INET)
        address.sin_addr.s_addr = inet_addr("127.0.0.1")
        var size = socklen_t(MemoryLayout<sockaddr_in>.size)
        let bound = withUnsafeMutablePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                bind(fd, $0, size) == 0 && listen(fd, 1) == 0 && getsockname(fd, $0, &size) == 0
            }
        }
        port = Int(UInt16(bigEndian: address.sin_port))
        guard bound else { return nil }
    }

    func close() { _ = Foundation.close(fd) }
}
