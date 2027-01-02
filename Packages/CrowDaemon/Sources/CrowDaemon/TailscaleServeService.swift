import CrowCore
import CrowEngine
import CrowIPC
import CrowPersistence
import Foundation
import NIOCore
import NIOPosix

/// Settings → Web access → Tailscale (`crow tailscale on`): gives this crowd an
/// HTTPS address on the tailnet with `tailscale serve`, checks that the address
/// reaches this crowd, and sets it up again when it is gone (ADR 0056).
///
/// - **No web password, no address.** It can't be turned on without one, and
///   the route is taken away when the password is.
/// - **Another app's port is left alone.** crowd takes 443, or the next of
///   ``ports`` that nobody has, and stays there. It writes only where the port
///   is free or its own.
/// - **Checked by machine id.** Every 30 s crowd opens the address itself and
///   asks who is there. While that is this crowd, nothing else runs; `tailscale`
///   is read again when it isn't, and every five minutes.
/// - **Never public.** `tailscale funnel` isn't run, and a port it opens isn't
///   used. Funnel turned on later for crowd's port is reported, not changed.
/// - **One tailnet.** It works on the tailnet it was turned on for. On another
///   one, such as after a switch to a work account, crowd sets nothing up and
///   says so. It removes a route only on the tailnet that has it.
/// - **The route stays when crowd stops,** so the address works again as soon
///   as crowd does.
///
/// The rules come from T3 Code's `manageTailscaleServe`; see `TailscaleServe`.
actor TailscaleServeService {
    private typealias Tailnet = TailscaleServeSettings.Tailnet

    /// The shape of ``snapshot()``.
    static let version = 1
    static let interval: TimeInterval = 30
    static let soonInterval: TimeInterval = 5
    /// How long a new address may take before silence counts as a problem.
    /// Tailscale gets its first certificate on the first visit.
    static let settleTime: TimeInterval = 180
    /// A full look at Tailscale after this many good answers: nothing else
    /// would show that Funnel was turned on.
    static let goodChecksPerRead = 10
    /// The same for an address that doesn't answer yet, asked every 5 s.
    static let earlyChecksPerRead = 6
    /// 443 first: other Crows look only there.
    static let ports = [443, 8443, 9443, 10443]

    static let turnOnHint = "Set a web password, then turn on Settings → Web access → Tailscale, or run crow tailscale on"

    static func otherPortNote(_ url: String) -> String {
        "\(url) isn't on HTTPS port 443, the only port other Crows look on. It works in a browser and for MCP clients, "
            + "but crow machines peers on your other machines won't find this Crow. "
            + "A browser also sends Crow's sign-in cookie to the app on any other port of this machine's name, "
            + "so have only apps there that you trust with it. "
            + "To move it, free port 443 (tailscale serve status shows what has it), then turn the Tailscale switch off and on"
    }

    static func sharedNote(_ url: String, _ paths: [String]) -> String {
        "Another app is at \(paths.map { url + $0 }.joined(separator: " and ")). Its pages share Crow's address, "
            + "so they can do in Crow what you can. Move that app to another port"
    }

    enum State: String, Sendable {
        case off
        /// The address is set up and hasn't answered yet.
        case checking
        /// The address reaches this crowd.
        case ok
        /// Something keeps it from working. crowd tries again by itself.
        case problem
        /// Off, but the route couldn't be taken away yet.
        case removing
    }

    enum Reason: String, Sendable {
        case noPassword = "no_password"
        /// crowd listens on an address `tailscale serve` can't send to.
        case notLoopback = "not_loopback"
        case notInstalled = "not_installed"
        case notConnected = "not_connected"
        /// It was turned on for another tailnet than the present one.
        case otherTailnet = "other_tailnet"
        case httpsOff = "https_off"
        case noFreePort = "no_free_port"
        case portTaken = "port_taken"
        case funnel
        case notPermitted = "not_permitted"
        case noAnswer = "no_answer"
        case wrongAnswer = "wrong_answer"
        /// `tailscale` failed, or printed something crowd can't read.
        case tailscaleFailed = "tailscale_failed"
        case configFailed = "config_failed"
    }

    struct Status: Sendable, Equatable {
        var state: State
        var reason: Reason?
        var url: String?
        var message: String
        /// A command to run or a page to open. Nil when crowd waits, or the
        /// message says it all.
        var fix: String?
    }

    private let devRoot: String
    private let httpHost: String
    private let httpPort: Int
    private let identity: MachineIdentityStore
    private let tailscale: TailscaleCLI
    private let ask: @Sendable (String) async -> PeerProbe.Answer
    private let isListening: @Sendable (_ address: String, _ port: Int) async -> Bool
    private let now: @Sendable () -> Date
    private let log: @Sendable (String) -> Void

    private var status = Status(state: .off, message: "Off")
    private var checkedAt: Date?
    /// Other apps' paths on crowd's address, when Tailscale was last read.
    private var sharedPaths: [String] = []
    private var pass: Task<Void, Never>?
    /// Answers since Tailscale was last read.
    private var checksSinceRead = 0
    /// When the address in ``status`` began not to answer.
    private var silentSince: Date?

    init(
        devRoot: String,
        httpHost: String,
        httpPort: Int,
        identity: MachineIdentityStore = .shared,
        tailscale: TailscaleCLI = .live(),
        ask: @escaping @Sendable (String) async -> PeerProbe.Answer = { await SelfCheck.shared.ask($0) },
        isListening: @escaping @Sendable (String, Int) async -> Bool = { await TailscaleServeService.accepts($0, $1) },
        now: @escaping @Sendable () -> Date = { Date() },
        log: @escaping @Sendable (String) -> Void = { CrowLog.info($0) }
    ) {
        self.devRoot = devRoot
        self.httpHost = httpHost
        self.httpPort = httpPort
        self.identity = identity
        self.tailscale = tailscale
        self.ask = ask
        self.isListening = isListening
        self.now = now
        self.log = log
    }

    /// Run for the life of crowd.
    nonisolated func start() -> Task<Void, Never> {
        Task {
            while !Task.isCancelled {
                let wait = await self.tick()
                try? await Task.sleep(for: .seconds(wait))
            }
        }
    }

    /// One pass, and the seconds until the next.
    @discardableResult
    func tick() async -> TimeInterval {
        // One under way is this tick's.
        if let pass { await pass.value } else { await run(full: false) }
        return status.state == .checking ? Self.soonInterval : Self.interval
    }

    /// Look at everything now.
    func refresh() async { await run(full: true) }

    /// Turn it on or off, and wait for what comes of it. On is for the tailnet
    /// the machine is on now, also when it was on for another.
    func set(enabled: Bool) async throws {
        var here: Tailnet?
        if enabled {
            guard WebAuthGuard.hasPassword(ConfigStore.loadConfig(devRoot: devRoot)) else {
                throw RPCError.applicationError(
                    "Set a web password first (crow web-password set). Without one, anyone who opened the address would be refused")
            }
            if case .success(let tailnet) = await readStatus(), tailnet.isRunning { here = tailnet.this.map(Tailnet.init(of:)) }
        }
        let saved = save { settings in
            // Tailscale can't say now: the first tailnet it is on is the one.
            settings.tailnet = enabled ? here ?? settings.tailnet : nil
            settings.enabled = enabled
        }
        guard saved else { throw RPCError.applicationError("machine.json couldn't be saved, so nothing was changed") }
        log("[tailscale] turned \(enabled ? "on" : "off")")
        await run(full: true)
    }

    /// The address, while it is known to reach this crowd.
    func checkedURL() -> String? { status.state == .ok ? status.url : nil }

    /// One pass at a time. Every caller gets one that began after it asked, so
    /// it sees what the caller just saved.
    private func run(full: Bool) async {
        while let pass { await pass.value }
        let task = Task {
            await onePass(full: full)
            checkedAt = now()
            pass = nil
        }
        pass = task
        await task.value
    }

    // MARK: - One pass

    private func onePass(full: Bool) async {
        // A config caught mid-write changes nothing.
        guard let config = ConfigStore.loadConfig(devRoot: devRoot) else { return }
        let settings = identity.current().tailscale ?? TailscaleServeSettings()
        guard settings.enabled, WebAuthGuard.hasPassword(config) else {
            silentSince = nil
            let left: [Tailnet]
            switch await takeDown(settings.routes) {
            case .stuck: return
            case .done(let elsewhere): left = elsewhere
            }
            let rest = left.isEmpty ? nil : "Crow's address on \(Self.names(left)) is still set up there. "
                + "Crow takes it away when this machine is on that tailnet again"
            if settings.enabled {
                problem(.noPassword, (rest.map { "There is no web password. \($0). " }
                    ?? "There is no web password, so Crow took its Tailscale address away. ")
                    + "Set one and the address comes back", fix: "crow web-password set")
            } else if let rest {
                note(Status(state: .off, message: "Off. \(rest)"))
            } else if full {
                await lookWhileOff()
            } else if status.state != .off || !settings.routes.isEmpty {
                note(Status(state: .off, message: "Off"))
            }
            return
        }
        guard let target else {
            return problem(.notLoopback, "crowd listens on \(httpHost), and tailscale serve can only send to this machine itself. "
                + "Start crowd with --host 127.0.0.1")
        }
        if !full, await stillFine() { return }
        checksSinceRead = 0
        await bringUp(settings, target: target)
    }

    /// Where `tailscale serve` sends requests: loopback, which every web
    /// request has to come from.
    private var target: String? {
        switch httpHost.lowercased() {
        case "127.0.0.1", "localhost", "0.0.0.0", "*", "": return "http://127.0.0.1:\(httpPort)"
        case "::1", "[::1]": return "http://[::1]:\(httpPort)"
        case "::", "[::]": return "http://127.0.0.1:\(httpPort)"
        default: return nil
        }
    }

    /// The cheap check: open the known address. True when Tailscale needn't be
    /// read in this pass.
    private func stillFine() async -> Bool {
        guard let url = status.url, status.state == .ok || status.state == .checking else { return false }
        let limit = status.state == .ok ? Self.goodChecksPerRead : Self.earlyChecksPerRead
        guard checksSinceRead < limit else { return false }
        checksSinceRead += 1
        let wasOK = status.state == .ok
        let answer = await ask(url)
        if isThisCrowd(answer) {
            judge(answer, url: url)
            return true
        }
        return !wasOK
    }

    private func bringUp(_ settings: TailscaleServeSettings, target: String) async {
        let tailnet: TailscaleStatus
        switch await readStatus() {
        case .failure(let why): return await readFailed(why)
        case .success(let found): tailnet = found
        }
        guard tailnet.isRunning, let own = tailnet.this else {
            return problem(.notConnected, "Tailscale isn't connected (\(tailnet.state)). Crow sets its address up once it is",
                           fix: "tailscale up")
        }
        let here = Tailnet(of: own)
        if let chosen = settings.tailnet, !chosen.isSame(as: here) {
            // One left from when the switch was on for this tailnet.
            if let route = settings.route(on: here), case .stuck = await takeDown([route]) { return }
            return problem(.otherTailnet, "Tailscale was turned on for \(chosen.name), and this machine is on \(here.name) now, "
                + "so Crow has no address here. It works again once this machine is back on \(chosen.name). "
                + "To use \(here.name) instead, turn the Tailscale switch off and on")
        }
        // Also follows a new name of the tailnet.
        guard save({ settings in
            // The switch may have moved since this pass began.
            guard settings.enabled, settings.tailnet?.isSame(as: here) ?? true else { return }
            settings.tailnet = here
            for i in settings.routes.indices where settings.routes[i].tailnet.isSame(as: here) { settings.routes[i].tailnet = here }
        }) else { return saveFailed() }
        guard tailnet.httpsEnabled != false else {
            return problem(.httpsOff, "Your tailnet doesn't give out HTTPS certificates yet, and Crow needs one. "
                + "Turn on HTTPS Certificates there, and Crow does the rest", fix: "https://login.tailscale.com/admin/dns")
        }
        let serve: TailscaleServe
        switch await readServe() {
        case .failure(let why): return await readFailed(why)
        case .success(let found): serve = found
        }

        let known = settings.route(on: here)
        let port: Int
        if let known {
            port = known.port
        } else if let found = await pickPort(serve, tailnet, own) {
            port = found
        } else {
            return problem(.noFreePort, "Other apps have ports \(Self.ports.map(String.init).joined(separator: ", ")) on Tailscale, "
                + "and Crow doesn't take a port from another app. Free one of them", fix: "tailscale serve status")
        }
        let url = TailscaleServe.url(dnsName: own.dnsName, port: port)

        let holder = serve.holder(
            of: port, dnsName: own.dnsName, crowdPort: httpPort, formerPort: known?.crowdPort)
        var taken = holder == .other
        if holder == .nobody { taken = await hasListener(tailnet, port) }
        if taken {
            return problem(.portTaken, "Another app has port \(port) on Tailscale now, and Crow left it alone. "
                + "To use another port, turn the Tailscale switch off and on", fix: "tailscale serve status")
        }
        guard !serve.publicPorts.contains(port) else {
            return problem(.funnel, "Tailscale Funnel opens port \(port) of this machine to the internet. Crow didn't turn that on, "
                + "and doesn't change it", url: holder == .crowd ? url : nil,
                           fix: Self.command(TailscaleCLI.serveOnArguments(httpsPort: port, target: target)))
        }
        // The old route's record stays until the new one is there: should the
        // move fail, crowd still knows the old one as its own.
        guard holder == .stale && known != nil || remember(port, on: here) else { return saveFailed() }
        if holder != .crowd {
            guard await publish(port, target: target, dnsName: own.dnsName) else { return }
            // Not saved now, it is at the next full look.
            _ = remember(port, on: here)
            log("[tailscale] \(url) goes to this Crow")
            // A new address gets its time, also when the old one was silent.
            silentSince = nil
        }
        sharedPaths = serve.otherPaths(on: port, dnsName: own.dnsName, crowdPort: httpPort)
        judge(await ask(url), url: url)
    }

    /// Set the route up. True when Tailscale then has it: the command can end
    /// well without doing anything, or fail after it did.
    private func publish(_ port: Int, target: String, dnsName: String) async -> Bool {
        let change = await tailscale.serveOn(port, target)
        let byHand = Self.command(TailscaleCLI.serveOnArguments(httpsPort: port, target: target))
        switch change {
        case .notInstalled:
            notInstalled()
            return false
        case .notPermitted:
            notPermitted("set the address up")
            return false
        case .done, .failed: break
        }
        if case .success(let after) = await readServe(),
           after.holder(of: port, dnsName: dnsName, crowdPort: httpPort) == .crowd { return true }
        var why = "tailscale serve didn't set the address up"
        if case .failed(let said) = change { why = said }
        problem(.tailscaleFailed, "\(why). Run the command in a terminal to see what Tailscale says", fix: byHand)
        return false
    }

    /// A port for a first route: one that opens crowd already, set up by hand,
    /// else the first that is free. One that Funnel opens is neither.
    private func pickPort(_ serve: TailscaleServe, _ tailnet: TailscaleStatus, _ own: TailscaleStatus.Node) async -> Int? {
        func holder(_ port: Int) -> TailscaleServe.Holder {
            serve.publicPorts.contains(port) ? .other : serve.holder(of: port, dnsName: own.dnsName, crowdPort: httpPort)
        }
        if let set = serve.crowdPorts(dnsName: own.dnsName, crowdPort: httpPort).first(where: { holder($0) == .crowd }) {
            return set
        }
        for port in Self.ports {
            switch holder(port) {
            case .crowd, .stale: return port
            case .other: continue
            case .nobody: if await !hasListener(tailnet, port) { return port }
            }
        }
        return nil
    }

    /// Whether an app listens on `port` of a tailnet address by itself, with no
    /// `tailscale serve`. A route there would take its visitors.
    private func hasListener(_ tailnet: TailscaleStatus, _ port: Int) async -> Bool {
        for address in tailnet.addresses where await isListening(address, port) { return true }
        return false
    }

    private func isThisCrowd(_ answer: PeerProbe.Answer) -> Bool {
        guard case .crow(let found) = answer else { return false }
        return found.machineID == UUID(uuidString: identity.current().machineID)?.uuidString
    }

    /// What the answer at `url` means.
    private func judge(_ answer: PeerProbe.Answer, url: String) {
        if isThisCrowd(answer) {
            silentSince = nil
            return note(Status(state: .ok, url: url, message: "\(url) reaches this Crow"))
        }
        switch answer {
        case .crow, .notCrow:
            silentSince = nil
            problem(.wrongAnswer, "Something other than this Crow answers at \(url), though Tailscale sends it here. "
                + "Look for another machine with this name", url: url, fix: "tailscale status")
        case .noAnswer(let why):
            let since = silentSince ?? now()
            silentSince = since
            if now().timeIntervalSince(since) < Self.settleTime {
                note(Status(state: .checking, url: url, message: "\(url) is set up and doesn't answer yet (\(why)). "
                    + "A new address can take a minute or two, while Tailscale gets its certificate"))
            } else {
                problem(.noAnswer, "\(url) is set up in Tailscale, but this machine gets no answer there (\(why)). "
                    + "Try it on another device: if it opens there, only this check fails", url: url)
            }
        }
    }

    // MARK: - Turning off

    private enum TakeDown {
        /// Nothing of `routes` is left on the present tailnet. The tailnets
        /// that still have one; their records stay.
        case done(elsewhere: [Tailnet])
        /// The route couldn't be taken away. ``status`` says why.
        case stuck
    }

    /// Take crowd's own route on the present tailnet away and forget it. A
    /// root that is no longer crowd's, or is under a name this machine had
    /// before, is left: `off` would act on the present name.
    private func takeDown(_ routes: [TailscaleServeSettings.Route]) async -> TakeDown {
        guard !routes.isEmpty else { return .done(elsewhere: []) }
        func stuck(_ why: String, fix: String? = nil) -> TakeDown {
            note(Status(
                state: .removing, url: status.url,
                message: "Crow's address is still set up in Tailscale: \(why). Crow tries again by itself", fix: fix))
            return .stuck
        }
        let own: TailscaleStatus.Node
        switch await readStatus() {
        // Tailscale keeps its setup, so the record stays for when it is back.
        case .failure(.notInstalled): return .done(elsewhere: routes.map(\.tailnet))
        case .failure(.failed(let why)): return stuck(why)
        case .success(let found):
            guard let this = found.this else { return stuck("Tailscale isn't connected (\(found.state))", fix: "tailscale up") }
            own = this
        }
        let here = Tailnet(of: own)
        let elsewhere = routes.map(\.tailnet).filter { !$0.isSame(as: here) }
        guard let route = routes.first(where: { $0.tailnet.isSame(as: here) }) else { return .done(elsewhere: elsewhere) }
        func forgotten() -> TakeDown {
            guard save({ $0.routes.removeAll { $0.tailnet.isSame(as: here) } }) else {
                note(Status(state: .removing, message: "machine.json couldn't be saved. Crow tries again by itself"))
                return .stuck
            }
            return .done(elsewhere: elsewhere)
        }
        let port = route.port
        let crowdPorts = [httpPort, route.crowdPort]
        switch await readServe() {
        case .failure(.notInstalled): return stuck("Tailscale isn't installed")
        case .failure(.failed(let why)): return stuck(why)
        case .success(let serve):
            guard !serve.closedPorts.contains(port),
                  serve.hasCrowdRoot(on: port, dnsName: own.dnsName, crowdPorts: crowdPorts) else {
                log("[tailscale] port \(port) no longer opens this Crow; left as it is")
                return forgotten()
            }
        }
        let byHand = Self.command(TailscaleCLI.serveOffArguments(httpsPort: port))
        let change = await tailscale.serveOff(port)
        // As in `publish`, what Tailscale has now counts, not how the command ended.
        var isGone = change == .done
        if change != .notPermitted, case .success(let after) = await readServe() {
            isGone = !after.hasCrowdRoot(on: port, dnsName: own.dnsName, crowdPorts: crowdPorts)
        }
        if isGone {
            log("[tailscale] took \(TailscaleServe.url(dnsName: own.dnsName, port: port)) away")
            return forgotten()
        }
        switch change {
        case .notPermitted: return stuck("Tailscale takes changes only from root or its operator", fix: Self.operatorFix)
        case .failed(let why): return stuck(why, fix: byHand)
        case .notInstalled: return stuck("Tailscale isn't installed")
        case .done: return stuck("tailscale serve didn't take it away", fix: byHand)
        }
    }

    private static func names(_ tailnets: [Tailnet]) -> String { tailnets.map(\.name).joined(separator: " and ") }

    /// An address set up by hand, shown while the switch is off.
    private func lookWhileOff() async {
        var found: String?
        if case .success(let tailnet) = await readStatus(), tailnet.isRunning, let own = tailnet.this,
           case .success(let serve) = await readServe() {
            let port = serve.crowdPorts(dnsName: own.dnsName, crowdPort: httpPort).first
            found = port.map { TailscaleServe.url(dnsName: own.dnsName, port: $0) }
            sharedPaths = port.map { serve.otherPaths(on: $0, dnsName: own.dnsName, crowdPort: httpPort) } ?? []
        }
        note(Status(state: .off, url: found, message: found.map {
            "Off, but tailscale serve sends \($0) to this Crow: that was set up outside this switch. "
                + "Turn it on to have Crow check and repair that address"
        } ?? "Off"))
    }

    // MARK: - The record in machine.json

    private func remember(_ port: Int, on tailnet: Tailnet) -> Bool {
        let route = TailscaleServeSettings.Route(tailnet: tailnet, port: port, crowdPort: httpPort)
        return save { settings in
            settings.routes.removeAll { $0.tailnet.isSame(as: tailnet) }
            settings.routes.append(route)
        }
    }

    private func save(_ change: (inout TailscaleServeSettings) -> Void) -> Bool {
        do {
            try identity.updateTailscale(change)
            return true
        } catch {
            return false
        }
    }

    private func saveFailed() {
        problem(.configFailed, "machine.json couldn't be saved, so Crow didn't touch Tailscale")
    }

    // MARK: - Reading Tailscale

    private func readStatus() async -> Result<TailscaleStatus, TailscaleCLI.Failure> {
        await tailscale.status().flatMap { data in
            TailscaleStatus.parse(data).map(Result.success)
                ?? .failure(.failed("tailscale status printed something Crow can't read"))
        }
    }

    private func readServe() async -> Result<TailscaleServe, TailscaleCLI.Failure> {
        await tailscale.serveStatus().flatMap { data in
            TailscaleServe.parse(data).map(Result.success)
                ?? .failure(.failed("tailscale serve status printed something Crow can't read"))
        }
    }

    /// Tailscale couldn't be read, and nothing was changed. That says nothing
    /// about an address that still answers.
    private func readFailed(_ why: TailscaleCLI.Failure) async {
        switch why {
        case .notInstalled: notInstalled()
        case .failed(let text):
            if status.state == .ok, let url = status.url, isThisCrowd(await ask(url)) { return }
            problem(.tailscaleFailed, "\(text). Crow changed nothing")
        }
    }

    // MARK: - Saying so

    private static let operatorFix = "sudo tailscale set --operator=$USER"

    private func notInstalled() {
        problem(.notInstalled, "Tailscale isn't installed on this machine", fix: "https://tailscale.com/download")
    }

    private func notPermitted(_ what: String) {
        problem(.notPermitted, "Crow may not \(what): Tailscale takes changes only from root or its operator. "
            + "Run the command once on this machine", fix: Self.operatorFix)
    }

    private func problem(_ reason: Reason, _ message: String, url: String? = nil, fix: String? = nil) {
        note(Status(state: .problem, reason: reason, url: url, message: message, fix: fix))
    }

    private func note(_ next: Status) {
        // When it changes, not every 30 s.
        if next.state != status.state || next.reason != status.reason, next.state != .off {
            log("[tailscale] \(next.message)")
        }
        status = next
    }

    private static func command(_ arguments: [String]) -> String {
        (["tailscale"] + arguments).joined(separator: " ")
    }

    /// What `tailscale-serve-get` and `-set` answer.
    func snapshot() -> [String: JSONValue] {
        func text(_ s: String?) -> JSONValue { s.map(JSONValue.string) ?? .null }
        let config = ConfigStore.loadConfig(devRoot: devRoot)
        let port = status.url.flatMap { URLComponents(string: $0) }.map { $0.port ?? 443 }
        return [
            "version": .int(Self.version),
            "enabled": .bool(identity.current().tailscale?.enabled ?? false),
            "password_set": .bool(WebAuthGuard.hasPassword(config)),
            "state": .string(status.state.rawValue),
            "reason": text(status.reason?.rawValue),
            "message": .string(status.message),
            "fix": text(status.fix),
            "url": text(status.url),
            "port": port.map { .int($0) } ?? .null,
            "port_note": text(status.url.flatMap { port == 443 ? nil : Self.otherPortNote($0) }),
            "shared_note": text(status.url.flatMap { sharedPaths.isEmpty ? nil : Self.sharedNote($0, sharedPaths) }),
            "checked_at": checkedAt.map { .string(machineISOString($0)) } ?? .null,
        ]
    }

    // MARK: - Listening

    /// Whether something takes TCP connections at `address:port`.
    static func accepts(_ address: String, _ port: Int) async -> Bool {
        do {
            let channel = try await ClientBootstrap(group: MultiThreadedEventLoopGroup.singleton)
                .connectTimeout(.seconds(1))
                .connect(host: address, port: port).get()
            try? await channel.close()
            return true
        } catch {
            return false
        }
    }
}
