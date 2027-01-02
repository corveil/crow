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
        case config, build, heartbeat, dispatch, key, agent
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
    /// The agent kinds installed when crowd started.
    var installedAgents: @Sendable () -> [AgentKind]
    /// The reader `crow machines peers` uses too (ADR 0055).
    var tailscale: TailscaleCLI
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
            installedAgents: { AgentRegistry.shared.allKnownAgents().filter(\.available).map(\.agent.kind) },
            tailscale: .live())
    }
}

struct MachineDoctor: Sendable {
    let devRoot: String
    let identity: MachineIdentityStore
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
        // Nothing chosen yet: as if every kind that works on a repo were.
        let chosen = settings?.kinds ?? []
        let kinds = chosen.isEmpty ? [.work, .explore, .review] : chosen
        async let keys = keyChecks(config, names: names)
        async let runtime = runtimeChecks(config, kinds: kinds)
        async let tailscale = tailscaleChecks(config)

        var checks = [await build]
        checks += Self.heartbeat(
            config: config, statuses: await host.heartbeats(), names: names, now: host.now())
        checks.append(Self.dispatch(config: config, settings: settings, only: only == nil ? nil : names.first))
        let (keyResults, secrets) = await keys
        checks += keyResults
        checks += await runtime
        if names.isEmpty {
            checks.append(.init(
                .workspace, .fail, "no workspace uploads session logs to a Corveil gateway, so no run can reach this machine",
                fix: "crow workspace edit --workspace <name> --upload-session-logs true (this also uploads its sessions' transcripts)"))
        }
        for name in names { checks += workspaceChecks(name, config: config, kinds: kinds) }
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
        config: AppConfig, statuses: [MachineHeartbeatService.DestinationStatus], names: [String], now: Date
    ) -> [MachineDoctorCheck] {
        guard ExperimentFlags.isOn(.machinesIdentity, in: config) else {
            return [.init(.heartbeat, .fail, "machines.identity is off, so Corveil doesn't know this machine",
                          fix: "crow flag on machines.identity")]
        }
        let mine = statuses.filter { !Set($0.workspaces).isDisjoint(with: names) }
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
                             fix: "If this gateway's key check below fails, fix that. If it is ok, the key isn't the cause: crowd keeps "
                                + "trying, so run this again in a few minutes")
            }
            guard let at = s.lastOKAt else {
                return .init(.heartbeat, .warn, subject, "no heartbeat was sent yet", fix: "Wait 30 s and run this again")
            }
            let age = max(0, Int(now.timeIntervalSince(at)))
            // No failure was recorded, yet several are missing: the sender is stuck.
            guard Double(age) <= 5 * MachineHeartbeat.interval else {
                return .init(.heartbeat, .warn, subject, "the last accepted heartbeat was \(age) s ago, and one goes every "
                    + "\(Int(MachineHeartbeat.interval)) s",
                             fix: "Wait 30 s and run this again. If it is still old, restart crowd")
            }
            return .init(.heartbeat, .ok, subject, "last accepted \(age) s ago")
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
                // `disable` keeps its allowlist for the next `enable`, so a saved one
                // is restated: a workspace left out of it isn't let in by this.
                let saved = settings?.workspaces ?? []
                let names = saved.isEmpty && only == nil
                    ? config.workspaces.filter(\.uploadSessionLogs).map(\.name)
                    : saved + (only.map { saved.contains($0) ? [] : [$0] } ?? [])
                fix = enable(names, settings, config)
            }
            return .init(.dispatch, .fail, reason, fix: fix)
        }
        guard let settings else { return .init(.dispatch, .ok, "on") }
        if let only, !settings.workspaces.contains(only) {
            return .init(.dispatch, .fail, only, "this machine doesn't take dispatched sessions for it",
                         fix: enable(settings.workspaces + [only], settings, config))
        }
        return .init(.dispatch, .ok, "takes \(settings.kinds.map(\.rawValue).joined(separator: ", ")) for "
            + settings.workspaces.joined(separator: ", "))
    }

    /// A flag `enable` isn't given keeps its value, so the limits and the
    /// approval setting stay as they were. It refuses a workspace that isn't
    /// configured here.
    private static func enable(
        _ names: [String], _ settings: MachineDispatchSettings?, _ config: AppConfig
    ) -> String {
        let workspaces = names.filter { name in config.workspaces.contains { $0.name == name } }
        let kinds = settings?.kinds.map(\.rawValue) ?? []
        let list = workspaces.isEmpty ? "<workspace>" : word(workspaces.joined(separator: ","))
        return "crow machine dispatch enable --workspaces \(list) --kinds "
            + (kinds.isEmpty ? "work,review" : kinds.joined(separator: ","))
    }

    // MARK: Keys

    /// The key dispatch uses for each of `names`' gateways: readable, and
    /// accepted by its Corveil. That is the machine key where one is set (ADR
    /// 0057); the gateway key beside it shows in the heartbeat. Gateways are
    /// asked at once, each reading its own key, so one locked reference
    /// or silent gateway costs only its own wait. Returns the keys too, for
    /// redacting.
    private func keyChecks(_ config: AppConfig, names: [String]) async -> ([MachineDoctorCheck], [String]) {
        var scoped = config
        scoped.workspaces = config.workspaces.filter { names.contains($0.name) }
        // Read anew, not from the picker's cache: the operator may have just fixed it.
        let secrets = DispatchSecretCache(resolve: host.resolveSecret)
        let tasks = dispatchKeyGroups(scoped).map { group in
            Task { () -> ([MachineDoctorCheck], [String]) in
                let (list, unresolved) = await withCheckedContinuation { continuation in
                    DispatchQueue.global(qos: .userInitiated).async {
                        continuation.resume(returning: DispatchDestination.all(
                            in: group, resolveSecret: secrets.resolveSecret))
                    }
                }
                guard !list.isEmpty else { return ([Self.unreadableKey(group, unresolved: unresolved)], []) }
                var found: [MachineDoctorCheck] = []
                for d in list { found.append(await self.keyCheck(d)) }
                return (found, list.map(\.key))
            }
        }
        var checks: [MachineDoctorCheck] = []
        var keys: [String] = []
        for task in tasks {
            let (found, read) = await task.value
            checks += found
            keys += read
        }
        return (checks, keys)
    }

    private static func unreadableKey(_ group: AppConfig, unresolved: Bool) -> MachineDoctorCheck {
        let subject = gatewayName(group.workspaces.first?.gateway?.baseURL ?? "", group.workspaces.map(\.name))
        if unresolved {
            let machine = group.workspaces.contains { $0.gateway?.machineKey != nil }
            return .init(.key, .fail, subject,
                         "the \(machine ? "machine " : "")key is an op:// reference that didn't resolve",
                         fix: "Unlock 1Password on this machine, check that op read works there for the reference "
                            + (machine ? "given to crow gateway machine-key set" : "in the gateway")
                            + ", and run this again")
        }
        return .init(.key, .fail, subject, "the gateway has no Corveil key (an x-citadel-api-key header)",
                     fix: keyFix(group.workspaces.map(\.name)))
    }

    private func keyCheck(_ d: DispatchDestination) async -> MachineDoctorCheck {
        let subject = Self.gatewayName(d.baseURL, d.workspaces)
        let addressFix = "Check the gateway's address and this machine's network: crow gateway get --workspace "
            + Self.word(d.workspaces.first ?? "")
        let machine = d.keyKind == .machine
        if let problem = d.keyProblem {
            return .init(.key, .fail, subject, problem, fix: Self.machineKeyFix(d.workspaces))
        }
        guard let request = CorveilDispatchAPI.whoami(baseURL: d.baseURL, apiKey: d.key) else {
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
        if reply.ok {
            // The poller needs to know whose the key is, or it takes no run.
            guard MachineDispatchService.userID(reply.body) != nil else {
                return .init(.key, .fail, subject, "Corveil answered, but didn't say whose the key is, so this machine takes no run",
                             fix: "Check that the address is Corveil's own, and that the key is yours and not a shared one: "
                                + "crow gateway get --workspace " + Self.word(d.workspaces.first ?? ""))
            }
            if let problem = d.orgProblem(whoami: reply.body) {
                return .init(.key, .fail, subject, problem, fix: d.expectedOrg == nil
                    ? DispatchDestination.confirmOrg(d.workspaces, MachineDispatchService.orgID(reply.body))
                    : Self.machineKeyFix(d.workspaces))
            }
            return .init(.key, .ok, subject, "Corveil accepts the \(machine ? "machine " : "")key")
        }
        if reply.status == 401 || reply.status == 403 {
            return .init(.key, .fail, subject, machine ? d.errorText(reply) : "Corveil refuses the key (\(reply.errorText))",
                         fix: machine ? Self.machineKeyFix(d.workspaces) : Self.keyFix(d.workspaces))
        }
        return .init(.key, .fail, subject, "Corveil answered \(reply.errorText)", fix: addressFix)
    }

    /// Never a command with the key in it: a command line ends up in shell
    /// history and transcripts.
    private static func keyFix(_ workspaces: [String]) -> String {
        "Set a working Corveil key in Settings → Workspaces → \(workspaces.joined(separator: ", ")) → AI gateway"
    }

    private static func machineKeyFix(_ workspaces: [String]) -> String {
        "crow gateway machine-key set" + workspaces.map { " --workspace " + word($0) }.joined()
    }

    // MARK: Agents and the SDK runtime

    /// Work this machine takes, and the session it would start.
    private struct Taken {
        var what: String
        var kind: SessionKind
        var agent: AgentKind
        /// Whether it is refused while the runtime is off for its kind.
        /// Otherwise it starts in a terminal then.
        var needsSDK = false
    }

    private static func taken(_ kinds: [MachineDispatchMode], config: AppConfig) -> [Taken] {
        var out: [Taken] = []
        let coding = config.agentKind(for: .work)
        // Antigravity is refused behind any gateway (`workspaceChecks`),
        // whatever the runtime.
        if kinds.contains(.work) || kinds.contains(.explore), coding != .antigravity {
            out.append(Taken(what: "work on an issue", kind: .work, agent: coding))
        }
        // `spawn-child` starts Claude Code for it, whatever the coding agent.
        if kinds.contains(.work) {
            out.append(Taken(what: "tasks without a ticket", kind: .work, agent: .claudeCode, needsSDK: true))
        }
        if kinds.contains(.review) {
            out.append(Taken(what: "reviews", kind: .review, agent: config.agentKind(for: .review)))
        }
        if kinds.contains(.manager) {
            out.append(Taken(what: "Managers", kind: .manager, agent: config.agentKind(for: .manager)))
        }
        return out
    }

    /// What a missing agent or the SDK runtime stops, of the work this machine takes. Each kind
    /// of session has its own runtime setting and agent. An agent that
    /// `SDKRuntimeSettings.needsHostCheck` names goes to a terminal when this
    /// host can't start it on the SDK, so only Claude Code is stopped by that.
    private func runtimeChecks(_ config: AppConfig, kinds: [MachineDispatchMode]) async -> [MachineDoctorCheck] {
        let taken = Self.taken(kinds, config: config)
        guard !taken.isEmpty else { return [] }
        let sdk = config.sdkRuntime
        let off = taken.filter { $0.needsSDK && sdk.runtime(for: $0.kind) != .sdk }
        let installed = host.installedAgents()
        let missing = taken.filter { !installed.contains($0.agent) }
        let held = taken.filter {
            installed.contains($0.agent) && sdk.runtime(for: $0.kind) == .sdk && SDKRuntimeSettings.supports(agent: $0.agent, kind: $0.kind)
                && !SDKRuntimeSettings.needsHostCheck(agent: $0.agent)
        }
        let runtime = held.isEmpty ? nil : await host.runtime()
        let stopped = runtime?.ready(for: .claude) == false ? held : []
        // A fail only when nothing this machine takes can start.
        let refused = Set((off + missing + stopped).map(\.what))
        let status: MachineDoctorCheck.Status = refused.count == taken.count ? .fail : .warn
        func list(_ items: [Taken]) -> String { items.map(\.what).joined(separator: ", ") }

        var agents: [MachineDoctorCheck] = []
        for agent in Set(missing.map(\.agent)).sorted(by: { $0.rawValue < $1.rawValue }) {
            let stops = missing.filter { $0.agent == agent }
            agents.append(.init(.agent, status, "\(agent.rawValue) wasn't installed here when crowd started, which stops \(list(stops))",
                                fix: "Install it and restart crowd"
                                    + (stops.allSatisfy(\.needsSDK) ? "" : ", or choose another agent with crow agents set")))
        }
        if agents.isEmpty {
            let names = Set(taken.map(\.agent.rawValue)).sorted().joined(separator: ", ")
            agents.append(.init(.agent, .ok, "installed, for the work this machine takes: \(names)"))
        }
        var out: [MachineDoctorCheck] = []
        if !off.isEmpty {
            out.append(.init(.sdkRuntime, status, "off for work sessions, so \(list(off)) are refused. The fix also starts "
                + "every new coding session here on it",
                             fix: "crow agents set --sdk-runtime true --work-runtime sdk"))
        }
        if let runtime, !stopped.isEmpty {
            out.append(.init(.sdkRuntime, status, "it can't start Claude Code here, which stops \(list(stopped)): "
                + runtime.problems(for: .claude).joined(separator: " "),
                             fix: "Fix what it names, then check with crow agents runtime-status --refresh"))
        }
        if !held.isEmpty, runtime == nil {
            out.append(.init(.sdkRuntime, .warn, "this crowd can't check whether it can start \(list(held))",
                             fix: "crow agents runtime-status --refresh"))
        }
        guard out.isEmpty else { return agents + out }
        return agents + [.init(.sdkRuntime, .ok, held.isEmpty
            ? "nothing this machine takes needs it" : "it can start Claude Code here, for \(list(held))")]
    }

    // MARK: Workspaces and clones

    private func workspaceChecks(
        _ name: String, config: AppConfig, kinds: [MachineDispatchMode]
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
        // A Manager needs no repo, and a review gets a clone of its own.
        let takesRepos = kinds.contains { $0 != .manager }
        let needsClones = kinds.contains(.work) || kinds.contains(.explore)
        if needsClones, let why = AgentRuntimeEnvironment.noRouteRefusal(
            for: workspace.gateway, agent: config.agentKind(for: .work)) {
            // Tasks without a ticket, reviews and Managers don't use the coding agent.
            problems.append(.init(.workspace, kinds.allSatisfy { $0 == .explore } ? .fail : .warn, name,
                                  "work on an issue for it is refused: \(why)",
                                  fix: "Choose another agent for coding sessions: crow agents set --work claude-code"))
        }
        let clones = needsClones && hasFolder ? host.clones(folder) : []
        let jira = needsClones ? jiraTickets(workspace, clones: clones, config: config) : .none
        if takesRepos, (workspace.alwaysInclude + workspace.autoReviewRepos).isEmpty,
           let problem = Self.noRepos(name, kinds: kinds, jira: jira) {
            problems.append(problem)
        }
        if case .untracked(let reason) = jira {
            problems.append(.init(.workspace, .warn, name, "its Jira tickets are refused: \(reason)",
                                  fix: "crow workspace edit --workspace \(Self.word(name)) --jira-site <site> --jira-project-key <KEY>"))
        }
        if problems.isEmpty {
            problems.append(.init(.workspace, .ok, name, "its folder, gateway and session-log upload are in place"))
        }
        guard hasFolder, takesRepos else { return problems }
        if case .unplaced(let reason) = jira {
            problems.append(.init(.clone, .warn, name, "its Jira tickets are refused: \(reason)",
                                  fix: "Keep one clone in \(folder), or name exactly one of several in the workspace's repos"))
        }
        return problems + repoChecks(
            workspace, folder: folder, clones: clones, needsClones: needsClones,
            ticketless: kinds.contains(.work), jira: jira, config: config)
    }

    /// Whether this machine takes the workspace's Jira tickets. They go by
    /// project key and site, not by the repo list.
    private enum JiraTickets: Equatable {
        /// Its tasks aren't on Jira.
        case none
        case untracked(String)
        case unplaced(String)
        /// They open in the clone whose `origin` this is.
        case taken(slug: String)
    }

    private func jiraTickets(_ workspace: WorkspaceInfo, clones: [StartWorkClone], config: AppConfig) -> JiraTickets {
        guard workspace.derivedTaskProvider.lowercased() == "jira" else { return .none }
        let site = MCPSpawnURL.normalizedHost(workspace.jiraSite ?? "")
        let key = (workspace.jiraProjectKey ?? "").trimmingCharacters(in: .whitespaces).uppercased()
        guard !site.isEmpty, !key.isEmpty else { return .untracked("it has no Jira site or no project key") }
        switch MachineDispatchPolicy.trackedURL(
            "https://\(site)/browse/\(key)-1", kind: .issue, workspace: workspace.name, config: config) {
        case .failure(let refusal): return .untracked(refusal.message)
        case .success(let url):
            do {
                guard case .placed(let placed) = try locate(url, in: workspace, clones: clones, config: config),
                      placed.workspace.name == workspace.name
                else { return .unplaced("start-work opens them in another workspace") }
                return .taken(slug: placed.code.slug)
            } catch {
                return .unplaced((error as? StartWorkFailure)?.message ?? "\(error)")
            }
        }
    }

    /// What a workspace that lists no repo refuses. Nil: nothing it is sent.
    private static func noRepos(_ name: String, kinds: [MachineDispatchMode], jira: JiraTickets) -> MachineDoctorCheck? {
        var repo = "<owner/repo>"
        let fix = { "crow workspace edit --workspace \(word(name)) --always-include \(repo)" }
        switch jira {
        case .none, .untracked:
            return .init(.workspace, .fail, name, "it tracks no repo, so every ticket and pull request sent for it is refused",
                         fix: fix())
        case .taken(let slug): repo = word(slug)
        case .unplaced: break
        }
        var refused: [String] = []
        if kinds.contains(.review) { refused.append("pull requests") }
        if kinds.contains(.work) { refused.append("tasks without a ticket") }
        guard !refused.isEmpty else { return nil }
        return .init(.workspace, .warn, name, "it lists no repo, so it takes only Jira tickets: "
            + refused.joined(separator: " and ") + " are refused", fix: fix())
    }

    /// Where `start-work` places the issue at `url`, with only this
    /// workspace's clones to choose from. For a repo this workspace claims
    /// that is the whole answer: a clone in another workspace's folder opens
    /// the issue there, and the run is refused.
    private func locate(
        _ url: String, in workspace: WorkspaceInfo, clones: [StartWorkClone], config: AppConfig
    ) throws -> StartWorkPlacement.Location {
        try DispatchPlacement.locateIssue(url, config: config, devRoot: devRoot, clones: [workspace.id: clones])
    }

    /// Each repo the workspace names, put to the rules a run meets: an issue
    /// for it is tracked here (`MachineDispatchPolicy.trackedURL`) and placed
    /// here (`start-work`'s own rule), and a task with no issue finds a clone
    /// (`DispatchPlacement.holds`, which takes every clone the other does).
    private func repoChecks(
        _ workspace: WorkspaceInfo, folder: String, clones: [StartWorkClone], needsClones: Bool, ticketless: Bool,
        jira: JiraTickets, config: AppConfig
    ) -> [MachineDoctorCheck] {
        let name = workspace.name
        var out: [MachineDoctorCheck] = []
        var cloned = 0
        var seen: Set<String> = []
        // A pattern such as `acme/*` names no one repo to look for.
        for repo in workspace.alwaysInclude + workspace.autoReviewRepos
        where !repo.contains("*") && seen.insert(repo.lowercased()).inserted {
            func warn(_ text: String, fix: String) {
                out.append(.init(.clone, .warn, "\(name): \(repo)", text, fix: fix))
            }
            guard repo.contains("/") else {
                warn("it names no owner, so it matches no repo and work for it is refused",
                     fix: "Write it as owner/repo in the workspace's repos")
                continue
            }
            let url: String
            switch MachineDispatchPolicy.trackedURL(
                Self.issueURL(repo, workspace: workspace), kind: .issue, workspace: name, config: config) {
            case .success(let tracked): url = tracked
            case .failure(let refusal):
                if let owner = config.workspace(forRepoSlug: repo), owner.name != name {
                    warn("an issue or pull request for it opens in workspace \(owner.name), so one sent for \(name) is refused",
                         fix: "Send it to \(owner.name), or take it off that workspace's repos")
                } else {
                    warn("work for it is refused: \(refusal.message)", fix: "Correct it in the workspace's repos")
                }
                continue
            }
            guard needsClones else { continue }
            let refused = ticketless && !DispatchPlacement.holds(clones, repo: repo) ? "work for it" : "an issue sent for it"
            do {
                if case .placed = try locate(url, in: workspace, clones: clones, config: config) {
                    cloned += 1
                    continue
                }
            } catch {
                // It says which clone, and what to do about it.
                warn("\(refused) is refused: start-work can't use the clone it finds here",
                     fix: (error as? StartWorkFailure)?.message ?? "\(error)")
                continue
            }
            let clone = Self.cloneCommand(repo, workspace: workspace, folder: folder)
            let folderName = (repo as NSString).lastPathComponent.lowercased()
            if let taken = clones.first(where: { $0.isInFolder && $0.name.lowercased() == folderName }) {
                let origin = taken.remote.map { "\($0.slug) on \($0.host)" } ?? "unreadable"
                warn("\(taken.path) has another origin (\(origin)), so \(refused) is refused",
                     fix: "Make \(repo) that folder's origin, or move the folder away and then run \(clone)")
            } else {
                warn("it isn't cloned in the workspace's folder, so \(refused) is refused", fix: clone)
            }
        }
        guard needsClones else { return out }
        var untracked = Set(clones.filter(\.isUsable).compactMap(\.remote?.slug))
            .filter { config.workspace(forRepoSlug: $0) == nil }
        // The workspace's Jira tickets do open in this one.
        if case .taken(let slug) = jira { untracked.remove(slug) }
        if !untracked.isEmpty {
            let repos = untracked.sorted()
            // `--always-include` replaces the list, so the fix restates it.
            let list = (workspace.alwaysInclude + repos).map { "--always-include \(Self.word($0))" }
            out.append(.init(
                .clone, .warn, name, "cloned here but tracked by no workspace, so work for them is refused: "
                    + repos.joined(separator: ", "),
                fix: "crow workspace edit --workspace \(Self.word(name)) " + list.joined(separator: " ")))
        }
        if cloned > 0 {
            out.append(.init(.clone, .ok, name, "\(cloned) tracked repo\(cloned == 1 ? " is" : "s are") cloned here"))
        }
        return out
    }

    /// An issue's URL in `repo`, as a run would name it.
    private static func issueURL(_ repo: String, workspace: WorkspaceInfo) -> String {
        guard workspace.provider.lowercased() == "gitlab" else { return "https://github.com/\(repo)/issues/1" }
        return "https://\(MCPSpawnURL.normalizedHost(workspace.host ?? "gitlab.com"))/\(repo)/-/issues/1"
    }

    static func cloneCommand(_ repo: String, workspace: WorkspaceInfo, folder: String) -> String {
        let to = word("\(folder)/\((repo as NSString).lastPathComponent)")
        guard workspace.provider == "gitlab" else { return "gh repo clone \(word(repo)) \(to)" }
        let host = (workspace.host ?? "").trimmingCharacters(in: .whitespaces)
        return (host.isEmpty ? "" : "GITLAB_HOST=\(word(host)) ") + "glab repo clone \(word(repo)) \(to)"
    }

    // MARK: Tailscale

    private func tailscaleChecks(_ config: AppConfig) async -> [MachineDoctorCheck] {
        func warn(_ text: String, fix: String) -> [MachineDoctorCheck] { [.init(.tailscale, .warn, text, fix: fix)] }
        let status: TailscaleStatus
        switch await host.tailscale.status() {
        case .failure(.notInstalled):
            return warn("Tailscale isn't installed, so your other machines can't open this Crow",
                        fix: "Install it from https://tailscale.com/download and run tailscale up")
        case .failure(.failed(let why)):
            return warn("Tailscale can't be read: \(why)", fix: "Start Tailscale, then run this again")
        case .success(let data):
            guard let parsed = TailscaleStatus.parse(data) else {
                return warn("tailscale status printed something Crow can't read", fix: "Update Tailscale, then run this again")
            }
            status = parsed
        }
        guard status.isRunning else {
            return warn("Tailscale isn't connected (\(status.state))", fix: "tailscale up")
        }
        guard let this = status.this else {
            return warn("Tailscale gives this machine no DNS name, so it has no address to open",
                        fix: "Turn on MagicDNS in Tailscale's admin console, then run this again")
        }
        switch await host.tailscale.serveStatus() {
        case .failure(let failure):
            var why = "tailscale isn't installed"
            if case .failed(let text) = failure { why = text }
            return warn("what tailscale serve does can't be read: \(why)", fix: "Run tailscale serve status to see why")
        case .success(let data):
            return Self.serve(
                data, dnsName: this.dnsName, port: httpPort, hasPassword: config.webAuth != nil,
                findsPeers: ExperimentFlags.isOn(.machinesTailnet, in: config))
        }
    }

    /// Whether `tailscale serve` gives crowd's web UI an HTTPS address on
    /// the tailnet, and only there. What counts as one is
    /// `TailscaleStatus.servedPorts`' rule, so this and `crow machines peers`
    /// agree. `data` is `tailscale serve status --json`.
    static func serve(
        _ data: Data, dnsName: String, port: Int, hasPassword: Bool, findsPeers: Bool
    ) -> [MachineDoctorCheck] {
        guard let serve = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            return [.init(.tailscale, .warn, "tailscale serve status gave no answer Crow can read",
                          fix: "Run tailscale serve status to see why")]
        }
        // A `tailscale serve` left running in a terminal is under `Foreground`.
        let foreground = (serve["Foreground"] as? [String: Any])?.values.compactMap { $0 as? [String: Any] } ?? []
        let configs = [serve] + foreground
        func ports(_ config: [String: Any]) -> [String: Any] { config["TCP"] as? [String: Any] ?? [:] }
        func sites(_ config: [String: Any]) -> [String: Any] { config["Web"] as? [String: Any] ?? [:] }

        guard let url = TailscaleStatus.serveURL(data, dnsName: dnsName, port: port) else {
            var text = "tailscale serve doesn't pass HTTPS to this Crow, so your other machines can't open it"
            // Tailscale keeps an entry under the name the machine had.
            let old = configs.flatMap { sites($0).keys }
                .map { String($0.prefix(upTo: $0.lastIndex(of: ":") ?? $0.endIndex)).lowercased() }
                .first { $0 != dnsName && TailscaleStatus.serveURL(data, dnsName: $0, port: port) != nil }
            if let old { text += ". It still serves it as \(old), and this machine is now \(dnsName)" }
            // `serve` replaces what `/` on its port opens, and ends a Funnel
            // there, so an address in use is left to what has it. An entry
            // under another name isn't touched, and one that tries to reach
            // this Crow and misses may be replaced.
            let taken = foreground.contains { ports($0)["443"] != nil }
                || (ports(serve)["443"].map { ($0 as? [String: Any])?["HTTPS"] as? Bool != true } ?? false)
                || (sites(serve)["\(dnsName):443"].map { !onlyMisses($0, port: port) } ?? false)
            guard taken else { return [.init(.tailscale, .warn, text, fix: "tailscale serve --bg \(port)")] }
            let used = Set(configs.flatMap { ports($0).keys })
            let free = (8443...9443).first { $0 != port && !used.contains(String($0)) } ?? 8443
            return [.init(.tailscale, .warn, text + ". Port 443 already serves something else, so the fix uses another port, "
                + "where crow machines peers on your other machines doesn't look",
                          fix: "tailscale serve --https=\(free) --bg \(port)")]
        }
        var out: [MachineDoctorCheck] = []
        for served in TailscaleStatus.servedPorts(data, dnsName: dnsName, port: port) {
            let site = "\(dnsName):\(served)"
            // A funnel can be listed apart from the address it opens.
            guard configs.contains(where: { ($0["AllowFunnel"] as? [String: Any])?[site] as? Bool == true }) else { continue }
            let shared = configs.contains { ((sites($0)[site] as? [String: Any])?["Handlers"] as? [String: Any])?.count ?? 0 > 1 }
            out.append(.init(.tailscale, .warn, "\(TailscaleStatus.siteURL(dnsName, port: served)) is open to the internet "
                + "through Tailscale Funnel" + (shared ? ". The fix also takes the other paths on that address off the internet" : ""),
                             fix: "tailscale serve --https=\(served) --bg \(port), which keeps it on your tailnet"))
        }
        if !hasPassword {
            out.append(.init(.tailscale, .warn, "\(url) reaches this Crow, but with no web password it refuses every other machine",
                             fix: "crow web-password set"))
        }
        if findsPeers, url != TailscaleStatus.siteURL(dnsName, port: 443) {
            out.append(.init(.tailscale, .warn, "\(url) reaches this Crow, but your other Crows look for it on port 443",
                             fix: "Move what uses port 443 to another port, then run tailscale serve --bg \(port)"))
        }
        return out.isEmpty ? [.init(.tailscale, .ok, "\(url) reaches this Crow on your tailnet")] : out
    }

    /// Whether a site has only `/`, sent to crowd's port in a way that doesn't
    /// reach it (another scheme, or a path), so replacing it loses nothing.
    private static func onlyMisses(_ site: Any, port: Int) -> Bool {
        guard let handlers = (site as? [String: Any])?["Handlers"] as? [String: Any], handlers.count == 1,
              let proxy = (handlers["/"] as? [String: Any])?["Proxy"] as? String else { return false }
        return URLComponents(string: proxy).map { $0.port == port && ["127.0.0.1", "localhost"].contains($0.host ?? "") } ?? false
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
