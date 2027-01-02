import CrowCore
import CrowEngine
import CrowIPC
import CrowPersistence
import Foundation

// `crow machine doctor`: why this machine can't take work, before anyone
// sends it some. What a run meets when it arrives (`MachineDispatchPolicy`,
// `start-work`, `spawn-child`) is asked here ahead of time, and each problem
// comes with what fixes it.
//
// It changes nothing. It reads the config, the workspace folders and
// `machine.json`, reads each gateway's key and asks that gateway's `whoami`
// with it, and runs `tailscale status` and `tailscale serve status`. Nothing
// is logged, and every line is redacted against the keys it read.

/// One finding: what was checked, how it is, and what fixes it.
struct MachineDoctorCheck: Sendable, Equatable {
    enum Area: String, Sendable {
        case config, build, heartbeat, dispatch, key
        case sdkRuntime = "sdk_runtime"
        case workspace, clone, tailscale
    }

    enum Status: String, Sendable {
        case ok
        /// Some work, or the way to reach this machine, is missing.
        case warn
        /// No work sent here starts, or none for this workspace or gateway.
        case fail
    }

    var area: Area
    var status: Status
    /// The workspace, repo or gateway it is about.
    var subject: String?
    var text: String
    /// A command to run, or what to do. Nil when there is nothing to fix.
    var fix: String?

    init(_ area: Area, _ status: Status, _ subject: String?, _ text: String, fix: String? = nil) {
        self.area = area
        self.status = status
        self.subject = subject
        self.text = text
        self.fix = fix
    }

    init(_ area: Area, _ status: Status, _ text: String, fix: String? = nil) {
        self.init(area, status, nil, text, fix: fix)
    }

    var json: JSONValue {
        .object([
            "check": .string(area.rawValue), "status": .string(status.rawValue),
            "subject": subject.map { .string($0) } ?? .null, "text": .string(text),
            "fix": fix.map { .string($0) } ?? .null,
        ])
    }
}

/// What the doctor reads from the host. Injected so tests never run a
/// process, read a vault or reach the network.
struct MachineDoctorHost: Sendable {
    var loadConfig: @Sendable () -> AppConfig?
    /// An `op://` reference's secret. Blocks; called off the cooperative pool.
    var resolveSecret: @Sendable (String) -> String?
    var transport: any MachineHeartbeatTransport
    /// The running build, `<version>+<short sha>`.
    var build: @Sendable () -> String?
    /// The last comparison with main. Not asked for anew: GitHub is slow and limited.
    var update: @Sendable () async -> VersionUpdateStatus?
    var heartbeats: @Sendable () async -> [MachineHeartbeatService.DestinationStatus]
    /// A fresh SDK runtime host check. Nil: this crowd has none.
    var runtime: @Sendable () async -> AgentRuntimeStatus?
    var clones: @Sendable (_ folder: String) -> [StartWorkClone]
    var folderExists: @Sendable (_ path: String) -> Bool
    /// `tailscale <args>`'s output: nil when it isn't installed, "" when it
    /// didn't answer.
    var tailscale: @Sendable (_ args: [String]) async -> String?
    var now: @Sendable () -> Date = { Date() }

    static func live(
        devRoot: String, heartbeat: MachineHeartbeatService?, runtime: AgentRuntimeStatusService?,
        update: VersionUpdateService?
    ) -> MachineDoctorHost {
        MachineDoctorHost(
            loadConfig: { ConfigStore.loadConfig(devRoot: devRoot) },
            resolveSecret: { GatewayResolver.opRead($0) },
            transport: URLSessionHeartbeatTransport(),
            build: { CrowVersionHeader.current },
            update: { await update?.cachedStatus },
            heartbeats: { await heartbeat?.statuses() ?? [] },
            runtime: { await runtime?.status(refresh: true) },
            clones: { StartWorkCloneScan.scan($0) },
            folderExists: { path in
                var isDir: ObjCBool = false
                return FileManager.default.fileExists(atPath: path, isDirectory: &isDir) && isDir.boolValue
            },
            tailscale: { await Self.runTailscale($0) })
    }

    /// The Mac app's own binary is the CLI too, when told so.
    private static let macAppBinary = "/Applications/Tailscale.app/Contents/MacOS/Tailscale"

    private static func runTailscale(_ args: [String]) async -> String? {
        let found = ShellEnvironment.shared.findExecutable("tailscale")
            ?? (FileManager.default.isExecutableFile(atPath: macAppBinary) ? macAppBinary : nil)
        guard let found else { return nil }
        return await BinaryIdentityProbe.run(
            arguments: ["TAILSCALE_BE_CLI=1", found] + args, runner: ProcessShellRunner(),
            timeoutNanos: 5_000_000_000)
    }
}

struct MachineDoctor: Sendable {
    let devRoot: String
    let identity: MachineIdentityStore
    let httpHost: String
    let httpPort: Int
    let host: MachineDoctorHost

    struct UnknownWorkspace: Error { let name: String }

    /// Every check, or only what concerns `workspace`.
    func run(workspace only: String?) async throws -> [MachineDoctorCheck] {
        guard let config = host.loadConfig() else {
            return [.init(.config, .fail, "config.json couldn't be read, so nothing else was checked",
                          fix: "Check that \(devRoot)/.claude/config.json is valid JSON, then run this again")]
        }
        let settings = identity.current().dispatch
        let names: [String]
        if let only {
            guard let match = config.workspaces.first(where: { $0.name.caseInsensitiveCompare(only) == .orderedSame })
            else { throw UnknownWorkspace(name: only) }
            names = [match.name]
        } else if let chosen = settings?.workspaces, !chosen.isEmpty {
            names = chosen
        } else {
            names = config.workspaces.filter(\.uploadSessionLogs).map(\.name)
        }

        async let build = Self.build(host.build(), update: host.update())
        async let keys = keyChecks(config, only: only == nil ? nil : names.first)
        async let runtime = runtimeChecks(config)
        async let tailscale = tailscaleChecks(config)

        var checks = [await build]
        checks += Self.heartbeat(
            config: config, statuses: await host.heartbeats(), only: only == nil ? nil : names.first, now: host.now())
        checks.append(Self.dispatch(config: config, settings: settings, only: only == nil ? nil : names.first))
        let (keyResults, secrets) = await keys
        checks += keyResults
        checks += await runtime
        if names.isEmpty {
            checks.append(.init(
                .workspace, .fail, "no workspace uploads session logs to a Corveil gateway, so no run can reach this machine",
                fix: "crow workspace edit --workspace <name> --upload-session-logs true (this also uploads its sessions' transcripts)"))
        }
        for name in names { checks += workspaceChecks(name, config: config, kinds: settings?.kinds) }
        checks += await tailscale
        // A server can echo a key back in its error.
        return checks.map { check in
            var out = check
            out.text = MachineHeartbeat.redacting(check.text, secrets)
            out.subject = check.subject.map { MachineHeartbeat.redacting($0, secrets) }
            out.fix = check.fix.map { MachineHeartbeat.redacting($0, secrets) }
            return out
        }
    }

    // MARK: Build

    static func build(_ version: String?, update: VersionUpdateStatus?) -> MachineDoctorCheck {
        guard let version else {
            return .init(.build, .warn, "this crowd doesn't know its own build",
                         fix: "Install Crow with make install or from a release, then restart crowd")
        }
        guard let update, update.state == .behind else {
            let compared = update?.state == .upToDate ? "up to date with main" : "not compared with main (crow version check does)"
            return .init(.build, .ok, "crowd \(version), \(compared)")
        }
        let by = update.behindBy.map { "\($0) commit\($0 == 1 ? "" : "s") behind main" } ?? "behind main"
        return .init(.build, .warn, "crowd \(version) is \(by): it may refuse what a newer Crow sends",
                     fix: "Update Crow on this machine and restart crowd"
                        + (update.updateCommand.map { ": \($0)" } ?? ""))
    }

    // MARK: Heartbeat and opt-in

    static func heartbeat(
        config: AppConfig, statuses: [MachineHeartbeatService.DestinationStatus], only: String?, now: Date
    ) -> [MachineDoctorCheck] {
        guard ExperimentFlags.isOn(.machinesIdentity, in: config) else {
            return [.init(.heartbeat, .fail, "machines.identity is off, so Corveil doesn't know this machine",
                          fix: "crow flag on machines.identity")]
        }
        let mine = statuses.filter { only.map($0.workspaces.contains) ?? true }
        guard !mine.isEmpty else {
            return [.init(.heartbeat, .fail, "no heartbeat goes to Corveil: no workspace's gateway could be used yet",
                          fix: "Fix the key and workspace checks below, wait 30 s and run this again")]
        }
        return mine.map { s in
            let subject = gatewayName(s.baseURL, s.workspaces)
            switch s.paused {
            case "feature_disabled":
                return .init(.heartbeat, .fail, subject, CorveilFeature.offText(.machines),
                             fix: "Have a Corveil admin turn \(CorveilFeature.machines.rawValue) on for the org. "
                                + "crowd checks again within the hour, or at once when it restarts")
            case .some:
                return .init(.heartbeat, .fail, subject, s.lastError ?? "paused",
                             fix: "Use this machine with a key of the member who registered it, or have them forget it in Corveil")
            case nil: break
            }
            if s.consecutiveFailures > 0 {
                return .init(.heartbeat, .fail, subject, "the last heartbeat failed: \(s.lastError ?? "unknown error")",
                             fix: "See this gateway's key check below. crowd keeps trying")
            }
            guard let at = s.lastOKAt else {
                return .init(.heartbeat, .warn, subject, "no heartbeat was sent yet", fix: "Wait 30 s and run this again")
            }
            return .init(.heartbeat, .ok, subject, "last accepted \(max(0, Int(now.timeIntervalSince(at)))) s ago")
        }
    }

    static func dispatch(config: AppConfig, settings: MachineDispatchSettings?, only: String?) -> MachineDoctorCheck {
        // The poller's own reason, so the two never disagree.
        if let reason = MachineDispatchService.idleReason(config: config, settings: settings) {
            let fix: String
            if !ExperimentFlags.isOn(.machinesDispatch, in: config) {
                fix = "crow flag on machines.dispatch"
            } else if !ExperimentFlags.isOn(.machinesIdentity, in: config) {
                fix = "crow flag on machines.identity"
            } else {
                let names = only.map { [$0] } ?? config.workspaces.filter(\.uploadSessionLogs).map(\.name)
                fix = enable(names, settings)
            }
            return .init(.dispatch, .fail, reason, fix: fix)
        }
        guard let settings else { return .init(.dispatch, .ok, "on") }
        if let only, !settings.workspaces.contains(only) {
            return .init(.dispatch, .fail, only, "this machine doesn't take dispatched sessions for it",
                         fix: enable(settings.workspaces + [only], settings))
        }
        return .init(.dispatch, .ok, "takes \(settings.kinds.map(\.rawValue).joined(separator: ", ")) for "
            + settings.workspaces.joined(separator: ", "))
    }

    private static func enable(_ workspaces: [String], _ settings: MachineDispatchSettings?) -> String {
        let kinds = settings?.kinds.map(\.rawValue) ?? []
        let list = workspaces.isEmpty ? "<workspace>" : word(workspaces.joined(separator: ","))
        return "crow machine dispatch enable --workspaces \(list) --kinds "
            + (kinds.isEmpty ? "work,review" : kinds.joined(separator: ","))
    }

    // MARK: Keys

    /// Each gateway's key: readable, and accepted by its Corveil. Gateways
    /// are asked at once, each reading its own key, so one locked reference
    /// or silent gateway costs only its own wait. Returns the keys too, for
    /// redacting.
    private func keyChecks(_ config: AppConfig, only: String?) async -> ([MachineDoctorCheck], [String]) {
        var scoped = config
        if let only { scoped.workspaces = config.workspaces.filter { $0.name == only } }
        // Read anew, not from the picker's cache: the operator may have just fixed it.
        let secrets = DispatchSecretCache(resolve: host.resolveSecret)
        let tasks = dispatchKeyGroups(scoped).map { group in
            Task { () -> (MachineDoctorCheck, String?) in
                let (list, unresolved) = await withCheckedContinuation { continuation in
                    DispatchQueue.global(qos: .userInitiated).async {
                        continuation.resume(returning: MachineHeartbeatService.destinations(
                            in: group, resolveSecret: secrets.resolveSecret))
                    }
                }
                guard let d = list.first else { return (Self.unreadableKey(group, unresolved: unresolved), nil) }
                return (await self.keyCheck(d), d.apiKey)
            }
        }
        var checks: [MachineDoctorCheck] = []
        var keys: [String] = []
        for task in tasks {
            let (check, key) = await task.value
            checks.append(check)
            if let key { keys.append(key) }
        }
        return (checks, keys)
    }

    private static func unreadableKey(_ group: AppConfig, unresolved: Bool) -> MachineDoctorCheck {
        let subject = gatewayName(group.workspaces.first?.gateway?.baseURL ?? "", group.workspaces.map(\.name))
        if unresolved {
            return .init(.key, .fail, subject, "the key is an op:// reference that didn't resolve",
                         fix: "Unlock 1Password on this machine, check that op read works there for the reference "
                            + "in the gateway, and run this again")
        }
        return .init(.key, .fail, subject, "the gateway has no Corveil key (an x-citadel-api-key header)",
                     fix: keyFix(group.workspaces.map(\.name)))
    }

    private func keyCheck(_ d: MachineHeartbeatService.Destination) async -> MachineDoctorCheck {
        let subject = Self.gatewayName(d.baseURL, d.workspaces)
        let addressFix = "Check the gateway's address and this machine's network: crow gateway get --workspace "
            + Self.word(d.workspaces.first ?? "")
        guard let request = CorveilDispatchAPI.whoami(baseURL: d.baseURL, apiKey: d.apiKey) else {
            return .init(.key, .fail, subject, "the gateway's base URL is not an http(s) URL", fix: addressFix)
        }
        let reply: CorveilReply
        do {
            let (status, body) = try await host.transport.perform(request)
            reply = CorveilReply(status: status, body: body)
        } catch {
            return .init(.key, .fail, subject, "Corveil didn't answer: \(MachineHeartbeatService.describe(error))",
                         fix: addressFix)
        }
        if reply.ok { return .init(.key, .ok, subject, "Corveil accepts the key") }
        if reply.status == 401 || reply.status == 403 {
            return .init(.key, .fail, subject, "Corveil refuses the key (\(reply.errorText))",
                         fix: Self.keyFix(d.workspaces))
        }
        return .init(.key, .fail, subject, "Corveil answered \(reply.errorText)", fix: addressFix)
    }

    /// Never a command with the key in it: a command line ends up in shell
    /// history and transcripts.
    private static func keyFix(_ workspaces: [String]) -> String {
        "Set a working Corveil key in Settings → Workspaces → \(workspaces.joined(separator: ", ")) → AI gateway"
    }

    // MARK: SDK runtime

    private func runtimeChecks(_ config: AppConfig) async -> [MachineDoctorCheck] {
        guard config.sdkRuntime.runtime(for: .work) == .sdk else {
            return [.init(.sdkRuntime, .warn, "off for work sessions, so a task sent here without a ticket is refused",
                          fix: "crow agents set --sdk-runtime true --work-runtime sdk")]
        }
        return [Self.runtime(await host.runtime())]
    }

    static func runtime(_ status: AgentRuntimeStatus?) -> MachineDoctorCheck {
        guard let status else {
            return .init(.sdkRuntime, .warn, "on for work sessions, but this crowd can't check whether it runs",
                         fix: "crow agents runtime-status --refresh")
        }
        // `spawn-child` starts Claude Code for a dispatched task.
        guard status.ready(for: .claude) else {
            return .init(.sdkRuntime, .fail, "on for work sessions, but it can't start Claude Code here: "
                + status.problems(for: .claude).joined(separator: " "),
                         fix: "Fix what it names, then check with crow agents runtime-status --refresh")
        }
        return .init(.sdkRuntime, .ok, "on for work sessions, and it can start Claude Code here")
    }

    // MARK: Workspaces and clones

    private func workspaceChecks(
        _ name: String, config: AppConfig, kinds: [MachineDispatchMode]?
    ) -> [MachineDoctorCheck] {
        guard let workspace = config.workspaces.first(where: { $0.name == name }) else {
            return [.init(.workspace, .fail, name, "dispatch is on for it, but it isn't configured on this machine",
                          fix: "crow workspace add --name \(Self.word(name)), or leave it out of crow machine dispatch enable")]
        }
        var problems: [MachineDoctorCheck] = []
        let folder = "\(devRoot)/\(name)"
        let hasFolder = host.folderExists(folder)
        if !hasFolder {
            problems.append(.init(.workspace, .fail, name, "its folder is missing", fix: "mkdir -p \(Self.word(folder))"))
        }
        if workspace.gateway?.baseURL.trimmingCharacters(in: .whitespaces).isEmpty ?? true {
            problems.append(.init(.workspace, .fail, name, "it has no Corveil gateway, so no run can reach it here",
                                  fix: "Give it one in Settings → Workspaces → \(name) → AI gateway"))
        }
        if !workspace.uploadSessionLogs {
            problems.append(.init(
                .workspace, .fail, name, "it doesn't upload session logs, so Crow has no Corveil key for it and no run "
                    + "can reach it here",
                fix: "crow workspace edit --workspace \(Self.word(name)) --upload-session-logs true "
                    + "(this also uploads its sessions' transcripts)"))
        }
        // A Manager needs no repo; a review gets a clone of its own.
        let takesRepos = kinds.map { $0.contains { $0 != .manager } } ?? true
        let needsClones = kinds.map { $0.contains(.work) || $0.contains(.explore) } ?? true
        let tracked = workspace.alwaysInclude + workspace.autoReviewRepos
        if takesRepos, tracked.isEmpty {
            problems.append(.init(.workspace, .fail, name, "it tracks no repo, so every ticket and pull request sent for it is refused",
                                  fix: "crow workspace edit --workspace \(Self.word(name)) --always-include <owner/repo>"))
        }
        if problems.isEmpty {
            problems.append(.init(.workspace, .ok, name, "its folder, gateway and session-log upload are in place"))
        }
        guard needsClones, hasFolder else { return problems }
        return problems + cloneChecks(workspace, folder: folder, config: config)
    }

    /// What `MachineDispatchPolicy` refuses a work run for: a repo that isn't
    /// cloned here, one no workspace tracks, and one that opens elsewhere.
    private func cloneChecks(_ workspace: WorkspaceInfo, folder: String, config: AppConfig) -> [MachineDoctorCheck] {
        let clones = host.clones(folder)
        let name = workspace.name
        var out: [MachineDoctorCheck] = []
        var cloned = 0
        // A pattern such as `acme/*` names no one repo to look for.
        for repo in workspace.alwaysInclude where !repo.contains("*") {
            guard repo.contains("/") else {
                out.append(.init(.clone, .warn, "\(name): \(repo)", "it names no owner, so it matches no repo and work for it is refused",
                                 fix: "Write it as owner/repo in the workspace's always-include list"))
                continue
            }
            if let owner = config.workspace(forRepoSlug: repo), owner.name != name {
                out.append(.init(.clone, .warn, "\(name): \(repo)", "work for it opens in workspace \(owner.name), so a run sent "
                    + "for \(name) is refused", fix: "Send it to \(owner.name), or take it off that workspace's list"))
                continue
            }
            guard DispatchPlacement.holds(clones, repo: repo) else {
                out.append(.init(.clone, .warn, "\(name): \(repo)", "it isn't cloned in the workspace's folder, so work for it is refused",
                                 fix: Self.cloneCommand(repo, workspace: workspace, folder: folder)))
                continue
            }
            cloned += 1
        }
        let untracked = Set(clones.filter(\.isUsable).compactMap(\.remote?.slug))
            .filter { config.workspace(forRepoSlug: $0) == nil }.sorted()
        if !untracked.isEmpty {
            // `--always-include` replaces the list, so the fix restates it.
            let list = (workspace.alwaysInclude + untracked).map { "--always-include \(Self.word($0))" }
            out.append(.init(
                .clone, .warn, name, "cloned here but tracked by no workspace, so work for them is refused: "
                    + untracked.joined(separator: ", "),
                fix: "crow workspace edit --workspace \(Self.word(name)) " + list.joined(separator: " ")))
        }
        if cloned > 0 {
            out.append(.init(.clone, .ok, name, "\(cloned) tracked repo\(cloned == 1 ? " is" : "s are") cloned here"))
        }
        return out
    }

    static func cloneCommand(_ repo: String, workspace: WorkspaceInfo, folder: String) -> String {
        let to = word("\(folder)/\((repo as NSString).lastPathComponent)")
        guard workspace.provider == "gitlab" else { return "gh repo clone \(word(repo)) \(to)" }
        let host = (workspace.host ?? "").trimmingCharacters(in: .whitespaces)
        return (host.isEmpty ? "" : "GITLAB_HOST=\(word(host)) ") + "glab repo clone \(word(repo)) \(to)"
    }

    // MARK: Tailscale

    private func tailscaleChecks(_ config: AppConfig) async -> [MachineDoctorCheck] {
        guard let status = await host.tailscale(["status", "--json", "--peers=false"]) else {
            return [.init(.tailscale, .warn, "Tailscale isn't installed, so your other machines can't open this Crow",
                          fix: "Install it from https://tailscale.com/download and run tailscale up")]
        }
        guard let state = Self.jsonObject(status)?["BackendState"] as? String else {
            return [.init(.tailscale, .warn, "Tailscale didn't answer", fix: "Start Tailscale, then run this again")]
        }
        guard state == "Running" else {
            return [.init(.tailscale, .warn, "Tailscale isn't connected (\(state))", fix: "tailscale up")]
        }
        let serve = Self.jsonObject(await host.tailscale(["serve", "status", "--json"]) ?? "")
        return Self.serve(serve, httpHost: httpHost, port: httpPort, hasPassword: config.webAuth != nil)
    }

    /// Whether `tailscale serve` gives crowd's web UI an HTTPS address on
    /// the tailnet, and only there. `serve` is its `status --json`.
    static func serve(_ serve: [String: Any]?, httpHost: String, port: Int, hasPassword: Bool) -> [MachineDoctorCheck] {
        guard let serve else {
            return [.init(.tailscale, .warn, "tailscale serve status gave no answer Crow can read",
                          fix: "Run tailscale serve status to see why")]
        }
        // A `tailscale serve` left running in a terminal is under `Foreground`.
        let configs = [serve] + ((serve["Foreground"] as? [String: Any])?.values.compactMap { $0 as? [String: Any] } ?? [])
        var found: (address: String, https: String, isPublic: Bool)?
        for config in configs {
            let tcp = config["TCP"] as? [String: Any] ?? [:]
            for (address, web) in (config["Web"] as? [String: Any] ?? [:]).sorted(by: { $0.key < $1.key }) {
                let handlers = (web as? [String: Any])?["Handlers"] as? [String: Any]
                let https = String(address.split(separator: ":").last ?? "")
                guard let proxy = (handlers?["/"] as? [String: Any])?["Proxy"] as? String,
                      reaches(proxy, httpHost: httpHost, port: port),
                      (tcp[https] as? [String: Any])?["HTTPS"] as? Bool == true else { continue }
                // A funnel can be listed apart from the address it opens.
                let isPublic = configs.contains { ($0["AllowFunnel"] as? [String: Any])?[address] as? Bool == true }
                if found == nil || isPublic { found = (address, https, isPublic) }
            }
        }
        guard let found else {
            return [.init(.tailscale, .warn, "tailscale serve doesn't pass HTTPS to this Crow, so your other machines can't open it",
                          fix: "tailscale serve --bg \(port)")]
        }
        let url = "https://" + (found.https == "443" ? String(found.address.dropLast(4)) : found.address)
        var out: [MachineDoctorCheck] = []
        if found.isPublic {
            out.append(.init(.tailscale, .warn, "\(url) is open to the internet through Tailscale Funnel",
                             fix: "tailscale serve --https=\(found.https) --bg \(port), which keeps it on your tailnet"))
        }
        if !hasPassword {
            out.append(.init(.tailscale, .warn, "\(url) reaches this Crow, but with no web password it refuses every other machine",
                             fix: "crow web-password set"))
        }
        return out.isEmpty ? [.init(.tailscale, .ok, "\(url) reaches this Crow on your tailnet")] : out
    }

    private static func reaches(_ proxy: String, httpHost: String, port: Int) -> Bool {
        guard let url = URLComponents(string: proxy), url.port == port, let target = url.host else { return false }
        return ["127.0.0.1", "localhost", "[::1]", "::1", httpHost].contains(target)
    }

    /// The JSON object in a command's output, which may begin with a warning
    /// line (the CLI and its daemon at different versions, say).
    static func jsonObject(_ output: String) -> [String: Any]? {
        guard let start = output.firstIndex(of: "{"), let end = output.lastIndex(of: "}"), start < end else { return nil }
        return try? JSONSerialization.jsonObject(with: Data(output[start...end].utf8)) as? [String: Any]
    }

    // MARK: Words

    /// "https://corveil.example (Acme, Beta)", without any sign-in a base URL carries.
    static func gatewayName(_ baseURL: String, _ workspaces: [String]) -> String {
        var shown = baseURL
        if var parts = URLComponents(string: baseURL) {
            parts.user = nil
            parts.password = nil
            parts.query = nil
            shown = parts.string ?? "the gateway"
        } else {
            shown = "the gateway"
        }
        return workspaces.isEmpty ? shown : "\(shown) (\(workspaces.joined(separator: ", ")))"
    }

    /// `text` as one shell word, so a fix can be pasted as it is.
    static func word(_ text: String) -> String {
        let plain = CharacterSet(charactersIn:
            "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789/._-+@%:,")
        guard !text.isEmpty, text.unicodeScalars.allSatisfy(plain.contains) else { return ShellLaunchArgs.shellQuote(text) }
        return text
    }
}

/// `machine-doctor` (`crow machine doctor`): a read, and local-only
/// (`RPCWebSocketHandler.localOnlyDenial`). It reads the gateway keys, which
/// can run `op read` here, and names folders on this machine. Not exported
/// over MCP.
func makeMachineDoctorHandlers(doctor: MachineDoctor) -> [String: CommandRouter.Handler] {
    [
        "machine-doctor": { params in
            try await mapRPCError {
                let workspace: String?
                switch params["workspace"] {
                case nil, .null?: workspace = nil
                case .string(let s)?: workspace = s
                default: throw RPCError.invalidParams("workspace must be a string")
                }
                let checks: [MachineDoctorCheck]
                do {
                    checks = try await doctor.run(workspace: workspace)
                } catch let unknown as MachineDoctor.UnknownWorkspace {
                    throw RPCError.invalidParams(
                        "no workspace named \(unknown.name) on this machine (crow workspace list shows them)")
                }
                let failures = checks.filter { $0.status == .fail }.count
                return [
                    "ok": .bool(failures == 0), "failures": .int(failures),
                    "warnings": .int(checks.filter { $0.status == .warn }.count),
                    "checks": .array(checks.map(\.json)),
                ]
            }
        },
    ]
}
