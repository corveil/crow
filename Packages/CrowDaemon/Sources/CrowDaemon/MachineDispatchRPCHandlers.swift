import CrowCore
import CrowEngine
import CrowIPC
import CrowPersistence
import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

/// Sending a session to another of your machines (crow#1824).
///
/// - `machine-dispatch-get` (read, `crow machine dispatch show`): this
///   machine's opt-in, the poller's state, the runs waiting for approval and
///   the recent ones. Carries no key.
/// - `machine-dispatch-set` (write, `crow machine dispatch enable|disable`):
///   the opt-in, local-only: a remote peer doesn't open this machine to
///   sessions sent from elsewhere.
/// - `machine-dispatch-approve` / `-decline` (write): the Inbox's Dispatch
///   card. Open to a signed-in browser, like answering any Inbox card; not
///   exported over MCP.
/// - `machines-list` (read, `crow machines list`): the owner's machines in
///   Corveil. With `machines.picker` on (crow#1832), each one's score inputs
///   and score (``machinesListWithScores``). `sessions: true` adds the live
///   sessions each one pushed to Corveil, while `machines.fleet` is on here.
/// - `dispatch-send` (write, `crow dispatch`): queue a session for one of
///   them. Local-only: it spends the Corveil key. With `machines.picker` on,
///   `--host auto` is picked by the scorer, and every send is logged as a pick.
/// - `dispatch-get` (read, `crow dispatch-status`): a queued run's state.
func makeMachineDispatchHandlers(
    identity: MachineIdentityStore = .shared,
    service: MachineDispatchService?,
    devRoot: String,
    transport: any MachineHeartbeatTransport = URLSessionHeartbeatTransport(),
    loadConfig: @escaping @Sendable (String) -> AppConfig? = { ConfigStore.loadConfig(devRoot: $0) },
    resolveSecret: @escaping @Sendable (String) -> String? = { GatewayResolver.opRead($0) },
    defaultLabel: @escaping @Sendable () -> String = { MachineHost.shortHostName() },
    now: @escaping @Sendable () -> Date = { Date() },
    // The machine picker (crow#1832), shared with the `create-manager` host
    // route. Nil: one built from the parameters above.
    picker: MachineHostPicker? = nil,
    // Where a session would land here, for asking this machine's policy
    // about a run before `--host auto` pins it here (crow#1832).
    placement: @escaping @Sendable (_ devRoot: String, _ config: AppConfig) -> DispatchPlacement = {
        DispatchPlacement.live(devRoot: $0, config: $1)
    }
) -> [String: CommandRouter.Handler] {
    let picker = picker ?? MachineHostPicker(
        devRoot: devRoot, identity: identity, transport: transport, loadConfig: loadConfig,
        resolveSecret: resolveSecret, defaultLabel: defaultLabel, now: now)
    // `crow dispatch` asks `dispatch-get` every 5 s while it waits, and each
    // call needs the keys of the gateway the run was queued on.
    let secrets = picker.secrets
    @Sendable func status() async -> [String: JSONValue] {
        let config = loadConfig(devRoot)
        let record = identity.current()
        var body: [String: JSONValue] = [
            "machine_id": .string(record.machineID),
            "label": .string(MachineIdentity.effectiveLabel(record, defaultLabel: defaultLabel())),
            "flag": .object([
                "key": .string(ExperimentSpec.machinesDispatch.key),
                "on": .bool(config.map { ExperimentFlags.isOn(.machinesDispatch, in: $0) } ?? false),
            ]),
            "identity_flag_on": .bool(config.map { ExperimentFlags.isOn(.machinesIdentity, in: $0) } ?? false),
            "enabled": .bool(record.dispatch?.enabled == true),
            "settings": record.dispatch.map(dispatchSettingsJSON) ?? .null,
        ]
        if let service {
            body.merge(await service.status()) { _, new in new }
        } else {
            body["active"] = .bool(false)
            body["idle_reason"] = .string("the dispatch poller isn't running in this crowd")
        }
        if let config, let reason = MachineDispatchService.idleReason(config: config, settings: record.dispatch) {
            body["active"] = .bool(false)
            body["idle_reason"] = .string(reason)
        }
        return body
    }

    /// Why there is no destination to ask: no key could be read, or no
    /// workspace uploads to a Corveil gateway.
    @Sendable func noDestination(unresolved: Bool) -> RPCError {
        .applicationError(unresolved
            ? "No Corveil key could be read: a workspace's key is an op:// reference that didn't resolve "
                + "(is 1Password unlocked?)."
            : "No workspace uploads session logs to a Corveil gateway, so Crow has no Corveil key to use. "
                + "Turn on session-log upload for a workspace on a Corveil gateway.")
    }

    // The Corveil calls, the picker's: the destinations of one key group
    // (its `op://` references read off the cooperative pool, each group in
    // its own task, so a slow or locked reference holds up no other gateway's
    // request), a request, an error, and one destination's machines.
    @Sendable func destinations(of group: AppConfig) async
        -> (list: [DispatchDestination], unresolved: Bool) {
        await picker.destinations(of: group)
    }

    @Sendable func perform(_ request: URLRequest?, _ d: DispatchDestination) async throws
        -> CorveilReply {
        try await picker.perform(request, d)
    }

    @Sendable func corveilError(
        _ reply: CorveilReply, _ d: DispatchDestination, feature: CorveilFeature?
    ) -> RPCError {
        picker.corveilError(reply, d, feature: feature)
    }

    @Sendable func machines(_ d: DispatchDestination) async throws -> [[String: Any]] {
        try await picker.machines(d)
    }

    return [
        "machine-dispatch-get": { _ in await status() },

        "machine-dispatch-set": { params in
            try await mapRPCError {
                guard let enabled = params["enabled"]?.boolValue else {
                    throw RPCError.invalidParams("enabled is required: true or false")
                }
                let current = identity.current().dispatch
                if !enabled {
                    if var settings = current {
                        settings.enabled = false
                        settings.updatedAt = Date()
                        try identity.setDispatch(settings)
                    }
                    CrowLog.info("[dispatch] this machine stopped taking dispatched sessions")
                    return await status()
                }
                func list(_ key: String) -> [String]? {
                    switch params[key] {
                    case .array(let values)?: return values.compactMap(\.stringValue)
                    case .string(let s)?: return s.split(separator: ",").map(String.init)
                    default: return nil
                    }
                }
                let settings: MachineDispatchSettings
                do {
                    settings = try MachineDispatchSettings.enabling(
                        workspaces: list("workspaces") ?? current?.workspaces ?? [],
                        kinds: list("kinds") ?? current?.kinds.map(\.rawValue) ?? [],
                        agents: list("agents") ?? current?.agents ?? [],
                        maxConcurrent: params["max_concurrent"]?.intValue ?? current?.maxConcurrent,
                        perHour: params["per_hour"]?.intValue ?? current?.perHour,
                        requireApproval: params["require_approval"]?.boolValue ?? current?.requireApproval ?? false)
                } catch let problem as MachineDispatchSettings.Problem {
                    throw RPCError.invalidParams(problem.description)
                }
                guard let config = loadConfig(devRoot) else {
                    throw RPCError.applicationError("config.json couldn't be read")
                }
                let known = Set(config.workspaces.map(\.name))
                let unknown = settings.workspaces.filter { !known.contains($0) }
                guard unknown.isEmpty else {
                    throw RPCError.invalidParams(
                        "no workspace named \(unknown.joined(separator: ", ")) on this machine "
                        + "(crow workspace list shows them)")
                }
                try identity.setDispatch(settings)
                CrowLog.info("[dispatch] this machine takes dispatched sessions: workspaces "
                    + "\(settings.workspaces.joined(separator: ",")), kinds "
                    + "\(settings.kinds.map(\.rawValue).joined(separator: ",")), at most \(settings.maxConcurrent) at "
                    + "once and \(settings.perHour) an hour" + (settings.requireApproval ? ", every run approved" : ""))
                var body = await status()
                var warnings: [String] = []
                if !ExperimentFlags.isOn(.machinesDispatch, in: config) {
                    warnings.append("machines.dispatch is off, so nothing is taken yet: crow flag on machines.dispatch")
                }
                if !ExperimentFlags.isOn(.machinesIdentity, in: config) {
                    warnings.append("machines.identity is off, and Corveil lets only a registered machine claim a run: "
                        + "crow flag on machines.identity")
                }
                // Which workspaces upload to a gateway with a key, without
                // reading any `op://` reference: the warning is about upload,
                // and `crow machine dispatch show` reports unread keys.
                let (dests, _) = DispatchDestination.all(in: config, resolveSecret: { _ in "unread" })
                let served = Set(dests.flatMap(\.workspaces))
                let unserved = settings.workspaces.filter { !served.contains($0) }
                if !unserved.isEmpty {
                    warnings.append("\(unserved.joined(separator: ", ")) doesn't upload session logs to a Corveil "
                        + "gateway, so no run can reach it here")
                }
                if !warnings.isEmpty { body["warning"] = .string(warnings.joined(separator: "; ")) }
                return body
            }
        },

        "machine-dispatch-approve": { params in
            try await mapRPCError {
                guard let service else { throw RPCError.applicationError("the dispatch poller isn't running") }
                guard let runID = params["run_id"]?.stringValue, UUID(uuidString: runID) != nil else {
                    throw RPCError.invalidParams("run_id is required (a UUID)")
                }
                do {
                    return try await service.approve(runID: runID)
                } catch let error as MachineDispatchService.ApprovalError {
                    throw RPCError.applicationError(error.message)
                }
            }
        },

        "machine-dispatch-decline": { params in
            try await mapRPCError {
                guard let service else { throw RPCError.applicationError("the dispatch poller isn't running") }
                guard let runID = params["run_id"]?.stringValue, UUID(uuidString: runID) != nil else {
                    throw RPCError.invalidParams("run_id is required (a UUID)")
                }
                do {
                    return try await service.decline(runID: runID)
                } catch let error as MachineDispatchService.ApprovalError {
                    throw RPCError.applicationError(error.message)
                }
            }
        },

        "machines-list": { params in
            try await mapRPCError {
                let me = identity.current().machineID.lowercased()
                guard let config = loadConfig(devRoot) else {
                    throw RPCError.applicationError("config.json couldn't be read")
                }
                // crow#1832: score inputs, scores and Automatic's pick.
                if picker.isOn(config) {
                    return try await machinesListWithScores(picker: picker, params: params, config: config)
                }
                // Every gateway at once, each reading its own key: one that
                // is slow, locked or silent costs the listing its own wait,
                // not one on top of every other's.
                let sessions = try machinesListSessions(params, config: config)
                let all = await picker.allRows(config, sessions: sessions == true)
                let rows = all.rows.map { machineRowJSON($0.machine, baseURL: $0.baseURL, thisMachineID: me) }
                let errors = all.errors, unresolved = all.unresolved
                guard all.asked > 0 else { throw noDestination(unresolved: unresolved) }
                var out: [String: JSONValue] = ["machines": .array(rows), "errors": .array(errors)]
                if unresolved {
                    out["warning"] = .string("a workspace's Corveil key is an op:// reference that didn't resolve, "
                        + "so the machines on its gateway aren't listed")
                }
                if let sessions { out.merge(machinesListSessionsJSON(sessions, errors: all.sessionErrors)) { $1 } }
                return out
            }
        },

        "dispatch-send": { params in
            try await mapRPCError {
                guard let workspace = params["workspace"]?.stringValue?.trimmingCharacters(in: .whitespaces),
                      !workspace.isEmpty else {
                    throw RPCError.invalidParams("workspace is required")
                }
                let url = params["url"]?.stringValue.flatMap { $0.isEmpty ? nil : $0 }
                let prompt = params["prompt"]?.stringValue.flatMap { $0.isEmpty ? nil : $0 }
                guard (url == nil) != (prompt == nil) else {
                    throw RPCError.invalidParams("give exactly one of url or prompt")
                }
                let repo = params["repo"]?.stringValue.flatMap { $0.isEmpty ? nil : $0 }
                if repo != nil, prompt == nil {
                    throw RPCError.invalidParams("repo goes with prompt: a ticketless work session on that repo")
                }
                var mode = params["mode"]?.stringValue?.lowercased()
                if let mode, MachineDispatchMode(rawValue: mode) == nil {
                    throw RPCError.invalidParams("mode must be work, explore, review or manager")
                }
                // A prompt with a repo is ticketless work (crow#1823); a
                // prompt alone starts a Manager.
                if mode == nil {
                    mode = url.map { $0.contains("/pull/") ? "review" : "work" } ?? (repo != nil ? "work" : "manager")
                }
                var autonomy: String?
                if let word = params["autonomy"]?.stringValue, !word.isEmpty {
                    guard let setting = SessionAutonomy(argument: word) else {
                        throw RPCError.invalidParams("autonomy must be ship, ask or hold")
                    }
                    autonomy = setting.dispatchWord
                    guard mode == "work" || mode == "explore" else {
                        throw RPCError.invalidParams("autonomy applies to work sessions only")
                    }
                }
                guard let config = loadConfig(devRoot) else {
                    throw RPCError.applicationError("config.json couldn't be read")
                }
                // Only the workspace's own gateway may carry its name and
                // prompt (ADR 0020): never another org's, even when it is
                // the only one left.
                let (workspaceName, d) = try dispatchSendDestination(
                    workspace: workspace, config: config, resolveSecret: secrets.resolveSecret)
                // Before anything about the run is sent.
                try await picker.checkOrg(d)
                let host = params["host"]?.stringValue?.trimmingCharacters(in: .whitespaces) ?? "auto"
                // crow#1832: with the picker on, `auto` is the scorer's pick
                // among the machines this gateway lists (this one included,
                // if it takes dispatch), and every send is logged as a pick.
                let pickerOn = picker.isOn(config)
                let pickRequest = MachinePickRequest(
                    workspace: workspaceName, agent: params["agent"]?.stringValue,
                    mode: mode.flatMap(MachineDispatchMode.init(rawValue:)), hasPrompt: prompt != nil,
                    promptBytes: prompt?.utf8.count)
                var pickRows: [[String: Any]]?
                var picked: MachineHostPicker.Resolution?
                // The best machine was passed over only because Corveil
                // doesn't report its opt-in: the run goes to Corveil's
                // routing, as before the picker, not pinned to the next best
                // (which would take that machine away from `auto`).
                var leftToCorveil: MachinePick?
                let target: String
                if pickerOn, host.isEmpty || host.lowercased() == "auto" {
                    let rows = try await machines(d)
                    pickRows = rows
                    // This machine is asked as the run would meet it here, so
                    // a run its own policy refuses isn't pinned to it.
                    var here = picker.thisMachine(route: .dispatch, config: config)
                    let record = picker.identity.current()
                    if let settings = record.dispatch, settings.enabled {
                        let run = CrowSessionRun(
                            id: UUID().uuidString, workspace: workspaceName, mode: mode,
                            ticketURL: mode == "review" ? nil : url, prURL: mode == "review" ? url : nil,
                            prompt: prompt, repo: repo, agent: params["agent"]?.stringValue,
                            autonomyJSON: autonomy.flatMap(jsonText))
                        here.dispatchRefusal = policyRefusalHere(
                            run, settings: settings, machineID: record.machineID, destination: d, config: config,
                            placement: placement(devRoot, config), installedAgents: picker.agentKinds(),
                            startsLastHour: service?.ledger.budgetCount(
                                since: now().addingTimeInterval(-DispatchLedger.budgetWindow),
                                destinationID: d.id) ?? 0)
                    }
                    let candidates = dispatchCandidates(picker: picker, rows: rows, config: config, here: here)
                    let pick = MachinePicker.pick(candidates, for: pickRequest, now: picker.now())
                    if pick.leftToCorveil {
                        leftToCorveil = pick
                    } else if let chosen = pick.chosen {
                        picked = .init(chosen: chosen, automatic: true, evaluations: pick.evaluations)
                    } else {
                        picker.record(via: "dispatch", automatic: true, request: pickRequest, chosen: nil,
                                      evaluations: pick.evaluations, outcome: "no_fit", error: pick.noFitMessage)
                        throw RPCError.applicationError(pick.noFitMessage + ". Nothing was sent.")
                    }
                    target = picked?.chosen.candidate.machineUID ?? "auto"
                } else if host.isEmpty || host.lowercased() == "auto" {
                    target = "auto"
                } else {
                    // A machine id or a label, looked up among the machines
                    // registered on this gateway. The target is sent as
                    // Corveil stores the id, which it matches by exact text:
                    // an id typed in another case still reaches the machine.
                    let isID = UUID(uuidString: host) != nil
                    let rows = try await machines(d)
                    pickRows = rows
                    let matches = rows.filter { machine in
                        let fields = isID ? ["machine_uid", "id"] : ["label"]
                        return fields.contains { (machine[$0] as? String)?.caseInsensitiveCompare(host) == .orderedSame }
                    }
                    guard matches.count == 1, let uid = matches[0]["machine_uid"] as? String else {
                        if isID {
                            throw RPCError.invalidParams(matches.isEmpty
                                ? "no machine with id \(host) is registered on workspace \(workspaceName)'s Corveil "
                                    + "gateway (crow machines list shows them)"
                                : "\(matches.count) machines match id \(host)")
                        }
                        throw RPCError.invalidParams(matches.isEmpty
                            ? "no machine labelled \(host) (crow machines list shows them)"
                            : "\(matches.count) machines are labelled \(host): pass its machine id")
                    }
                    target = uid
                }
                let body = CorveilDispatchAPI.EnqueueBody(
                    workspace: workspaceName, mode: mode,
                    ticketURL: mode == "review" ? nil : url, prURL: mode == "review" ? url : nil,
                    prompt: prompt, repo: repo,
                    agent: params["agent"]?.stringValue, autonomy: autonomy,
                    target: target, expiresIn: params["expires_in"]?.stringValue)
                // The pick as logged: the scorer's, or the machine named by
                // hand, scored for the record but never refused here.
                func recordPick(_ outcome: String, error: String? = nil, runID: String? = nil) {
                    guard pickerOn, let rows = pickRows else { return }
                    if let leftToCorveil {
                        picker.record(via: "dispatch", automatic: true, request: pickRequest, chosen: nil,
                                      evaluations: leftToCorveil.evaluations, outcome: outcome, error: error,
                                      runID: runID)
                        return
                    }
                    let candidates = dispatchCandidates(picker: picker, rows: rows, config: config)
                    let evaluations = picked?.evaluations
                        ?? candidates.map { MachinePicker.evaluate($0, for: pickRequest, now: picker.now()) }
                    let chosen = picked?.chosen.candidate ?? candidates.first {
                        $0.machineUID.caseInsensitiveCompare(target) == .orderedSame
                    }
                    picker.record(via: "dispatch", automatic: picked != nil, request: pickRequest, chosen: chosen,
                                  evaluations: evaluations, outcome: outcome, error: error, runID: runID)
                }
                let reply: CorveilReply
                do {
                    reply = try await perform(
                        CorveilDispatchAPI.enqueue(baseURL: d.baseURL, apiKey: d.key, body: body), d)
                } catch {
                    recordPick("failed", error: error.localizedDescription)
                    throw error
                }
                guard reply.ok else {
                    let error = corveilError(reply, d, feature: .dispatch)
                    recordPick("failed", error: error.localizedDescription)
                    throw error
                }
                var out = (try? JSONSerialization.jsonObject(with: reply.body) as? [String: Any])
                    .map(dispatchJSONObject) ?? [:]
                recordPick("queued", runID: out["run_id"]?.stringValue)
                if let picked {
                    out["host"] = MachineHostPicker.hostJSON(picked.chosen.candidate, automatic: true)
                } else if let pick = leftToCorveil, let best = pick.unconfirmedBest {
                    out["routing"] = .string("corveil")
                    out["best_unconfirmed"] = MachineHostPicker.unconfirmedJSON(best)
                    let next = pick.chosen.map {
                        ", \($0.candidate.label)\($0.candidate.isThisMachine ? " (this machine)" : "") included"
                    } ?? ""
                    out["warning"] = .string(MachineHostPicker.unconfirmedPhrase(best)
                        + ", so the run isn't pinned: Corveil routes it to the first "
                        + "opted-in machine to poll\(next). crow dispatch-status shows which, or that none has")
                }
                out["base_url"] = .string(d.baseURL)
                CrowLog.info("[dispatch] queued run \(out["run_id"]?.stringValue ?? "?") for \(target): "
                    + "\(mode ?? "work") in workspace \(workspaceName)")
                return out
            }
        },

        "dispatch-get": { params in
            try await mapRPCError {
                guard let runID = params["run_id"]?.stringValue, UUID(uuidString: runID) != nil else {
                    throw RPCError.invalidParams("run_id is required (a UUID)")
                }
                guard let config = loadConfig(devRoot) else {
                    throw RPCError.applicationError("config.json couldn't be read")
                }
                // The gateway `dispatch-send` queued it on (`crow dispatch`
                // passes it): only its keys are read and only it is asked.
                // Every gateway when it isn't given, or none here matches.
                let baseURL = params["base_url"]?.stringValue.flatMap { $0.isEmpty ? nil : $0 }
                let narrowed = baseURL.map { dispatchKeyGroups(config, baseURL: $0) } ?? []
                let groups = narrowed.isEmpty ? dispatchKeyGroups(config) : narrowed
                guard !groups.isEmpty else { throw noDestination(unresolved: false) }
                // Each group in its own task, reading its own key and asking
                // its own gateway; the first that knows the run answers. So
                // another org's locked key or silent gateway can't hold the
                // answer up, and one that fails can't hide it.
                let seen = DispatchSeenDestinations()
                let (stream, continuation) = AsyncStream.makeStream(of: DispatchGetOutcome.self)
                for group in groups {
                    Task {
                        let (list, unresolved) = await destinations(of: group)
                        var asked = 0
                        var lastError: String?
                        for d in list where seen.first(d.id) {
                            asked += 1
                            let reply: CorveilReply
                            do {
                                reply = try await perform(
                                    CorveilDispatchAPI.getRun(baseURL: d.baseURL, apiKey: d.key, runID: runID), d)
                            } catch {
                                lastError = error.localizedDescription
                                continue
                            }
                            if reply.status == 404 { continue }
                            guard reply.ok,
                                  let object = try? JSONSerialization.jsonObject(with: reply.body) as? [String: Any]
                            else {
                                // Reading a run is behind no switch of its own.
                                lastError = corveilError(reply, d, feature: nil).localizedDescription
                                continue
                            }
                            var out: [String: JSONValue] = [
                                "run_id": .string(runID.lowercased()), "base_url": .string(d.baseURL),
                            ]
                            for key in ["status", "output", "error", "expires_at", "created_at", "attempts"] {
                                if let value = object[key] { out[key] = dispatchJSONValue(value) }
                            }
                            if let claim = object["claim"] as? [String: Any],
                               let worker = claim["worker_id"] as? String {
                                out["worker_id"] = .string(worker)
                            }
                            continuation.yield(.found(out))
                            return
                        }
                        continuation.yield(.notFound(asked: asked, unresolved: unresolved, error: lastError))
                    }
                }
                var asked = 0, unresolved = false, answered = 0
                var lastError: String?
                for await outcome in stream {
                    switch outcome {
                    case .found(let out):
                        continuation.finish()
                        return out
                    case .notFound(let n, let u, let error):
                        asked += n
                        unresolved = unresolved || u
                        lastError = error ?? lastError
                    }
                    answered += 1
                    if answered == groups.count { break }
                }
                continuation.finish()
                guard asked > 0 else { throw noDestination(unresolved: unresolved) }
                throw RPCError.applicationError(lastError ?? ("no Corveil destination knows run \(runID)" + (unresolved
                    ? " (a workspace's Corveil key is an op:// reference that didn't resolve, so its gateway wasn't asked)"
                    : "")))
            }
        },
    ]
}

/// Where `dispatch-send` queues a run for `workspace`: the workspace as
/// configured here, and its own gateway's destination (ADR 0020: one key per
/// workspace), with its machine key when it has one (ADR 0057). Never another
/// gateway's, so a workspace's name and prompt only go to its own org's
/// Corveil. Throws, saying why, when the workspace isn't configured here or
/// its gateway can't be used; nothing is sent then.
func dispatchSendDestination(
    workspace name: String, config: AppConfig, resolveSecret: (String) -> String?
) throws -> (workspace: String, destination: DispatchDestination) {
    guard let workspace = config.workspaces.first(where: { $0.name == name })
        ?? config.workspaces.first(where: { $0.name.caseInsensitiveCompare(name) == .orderedSame }) else {
        throw RPCError.invalidParams("workspace \(name) isn't configured on this machine, so Crow can't tell which "
            + "Corveil gateway it belongs to. Nothing was sent.")
    }
    // Only this workspace's key is read: another org's slow or locked
    // `op://` reference never holds a send up.
    var own = config
    own.workspaces = [workspace]
    let (list, _) = DispatchDestination.all(in: own, resolveSecret: resolveSecret)
    if let d = list.first { return (workspace.name, d) }
    let why: String
    if let gateway = workspace.gateway, !gateway.baseURL.trimmingCharacters(in: .whitespaces).isEmpty {
        if !workspace.uploadSessionLogs {
            why = "doesn't upload session logs to its Corveil gateway, so Crow has no Corveil key for it here "
                + "(turn on session-log upload for it)"
        } else if DispatchDestination.hasKeyReference(workspace) {
            why = "names its Corveil \(gateway.machineKey == nil ? "" : "machine ")key by an op:// reference that didn't resolve (is 1Password unlocked?)"
        } else {
            why = "has no Corveil key Crow can read on its gateway"
        }
    } else {
        why = "has no Corveil gateway"
    }
    throw RPCError.applicationError("workspace \(workspace.name) \(why). Nothing was sent: a run only goes "
        + "through its own workspace's gateway.")
}

/// The opt-in as `machine-dispatch-get` shows it.
func dispatchSettingsJSON(_ s: MachineDispatchSettings) -> JSONValue {
    .object([
        "enabled": .bool(s.enabled),
        "workspaces": .array(s.workspaces.map(JSONValue.string)),
        "kinds": .array(s.kinds.map { .string($0.rawValue) }),
        "agents": .array(s.agents.map(JSONValue.string)),
        "max_concurrent": .int(s.maxConcurrent),
        "per_hour": .int(s.perHour),
        "require_approval": .bool(s.requireApproval),
        "updated_at": s.updatedAt.map { .string(machineISOString($0)) } ?? .null,
    ])
}

/// One `GET /api/crow/machines` row for `crow machines list`.
func machineRowJSON(_ m: [String: Any], baseURL: String, thisMachineID: String) -> JSONValue {
    var row: [String: JSONValue] = ["base_url": .string(baseURL)]
    for key in ["id", "machine_uid", "label", "os", "arch", "crow_version", "always_on", "online", "last_seen_at"] {
        if let value = m[key] { row[key] = dispatchJSONValue(value) }
    }
    let caps = m["capabilities"] as? [String: Any]
    row["workspaces"] = caps?["workspaces"].map(dispatchJSONValue) ?? .array([])
    row["agent_kinds"] = caps?["agent_kinds"].map(dispatchJSONValue) ?? .array([])
    // Corveil may not keep the heartbeat's dispatch block; null when it doesn't.
    row["dispatch"] = caps?["dispatch"].map(dispatchJSONValue) ?? .null
    // Only when the caller asked for them and they were read (`sessions`).
    if let sessions = m[MachineHostPicker.sessionsKey] { row["sessions"] = dispatchJSONValue(sessions) }
    row["this_machine"] = .bool((m["machine_uid"] as? String)?.lowercased() == thisMachineID)
    return .object(row)
}

/// A JSONSerialization value as a `JSONValue`, by way of its JSON text. An
/// `NSNumber` can't say portably whether it was a bool (`CFBooleanGetTypeID`
/// is Darwin-only, and Linux CI builds this), but the text it serializes to
/// does: `true`, not `1`. Anything that won't serialize is null.
func dispatchJSONValue(_ any: Any) -> JSONValue {
    guard let data = try? JSONSerialization.data(withJSONObject: any, options: [.fragmentsAllowed]),
          let value = try? JSONDecoder().decode(JSONValue.self, from: data) else { return .null }
    return value
}

func dispatchJSONObject(_ o: [String: Any]) -> [String: JSONValue] {
    o.mapValues(dispatchJSONValue)
}

/// The uploading workspaces of `config`, grouped by their gateway as
/// configured (base URL and headers, before any `op://` reference is read),
/// each group as a copy of `config` holding only its workspaces. The dispatch
/// RPCs read each group's key and ask its gateway in the group's own task, so
/// one org's slow or locked reference, or silent gateway, holds up no other
/// org's request (the poller and the heartbeat keep them apart through
/// ``GatewayKeys``). `baseURL`, when given, keeps only that gateway's groups.
func dispatchKeyGroups(_ config: AppConfig, baseURL: String? = nil) -> [AppConfig] {
    func base(_ url: String) -> String {
        let trimmed = url.trimmingCharacters(in: .whitespaces).lowercased()
        return trimmed.hasSuffix("/") ? String(trimmed.dropLast()) : trimmed
    }
    let wanted = baseURL.map(base)
    var order: [String] = []
    var members: [String: [WorkspaceInfo]] = [:]
    for workspace in config.workspaces where workspace.uploadSessionLogs {
        guard let gateway = workspace.gateway else { continue }
        let at = base(gateway.baseURL)
        if let wanted, at != wanted { continue }
        // The key dispatch sends: the machine key when one is set (ADR 0057).
        let headers = gateway.machineKey.map { ["machine-key: \($0)"] }
            ?? gateway.customHeaders.sorted { $0.key < $1.key }.map { "\($0.key): \($0.value)" }
        let key = ([at] + headers).joined(separator: "\n")
        if members[key] == nil { order.append(key) }
        members[key, default: []].append(workspace)
    }
    return order.map { key in
        var group = config
        group.workspaces = members[key] ?? []
        return group
    }
}

/// What one key group's task found for `dispatch-get`.
enum DispatchGetOutcome: Sendable {
    case found([String: JSONValue])
    /// Not through this group: how many destinations it asked, whether one
    /// of its keys didn't resolve, and the last error it got.
    case notFound(asked: Int, unresolved: Bool, error: String?)
}

/// The destinations already taken by one call's key groups: two groups whose
/// keys resolve alike ask their gateway once.
final class DispatchSeenDestinations: @unchecked Sendable {
    private let lock = NSLock()
    private var ids: Set<String> = []

    /// True the first time `id` is seen.
    func first(_ id: String) -> Bool {
        lock.withLock { ids.insert(id).inserted }
    }
}

/// `op://` reads for the dispatch RPCs, kept a few minutes. `crow dispatch`
/// asks `dispatch-get` every 5 s while it waits, and each call needs the
/// keys of the run's gateway: without this, a 15-minute wait would run
/// `op read` about 180 times per such workspace. A key that was read is kept
/// for ``ttl``; a read that failed (1Password locked, say) for
/// ``failedTTL``, so unlocking it is noticed within a minute. Only in
/// memory, as the destinations that hold the keys already are.
final class DispatchSecretCache: @unchecked Sendable {
    static let ttl: TimeInterval = 5 * 60
    static let failedTTL: TimeInterval = 60

    private let lock = NSLock()
    private var reads: [String: (value: String?, at: Date)] = [:]
    private let resolve: @Sendable (String) -> String?
    private let now: @Sendable () -> Date

    init(resolve: @escaping @Sendable (String) -> String?, now: @escaping @Sendable () -> Date = { Date() }) {
        self.resolve = resolve
        self.now = now
    }

    func resolveSecret(_ reference: String) -> String? {
        let at = now()
        if let kept = lock.withLock({ reads[reference] }),
           at.timeIntervalSince(kept.at) < (kept.value == nil ? Self.failedTTL : Self.ttl) {
            return kept.value
        }
        // Outside the lock: `op read` can take a while.
        let value = resolve(reference)
        lock.withLock { reads[reference] = (value, at) }
        return value
    }
}

/// Why this machine's own dispatch policy would refuse `run`, the run `crow
/// dispatch` is about to send, or nil (crow#1832). The policy is asked
/// itself, with the facts it reads when a run arrives, so `--host auto`
/// never pins a run here that this machine would claim and fail. The sender
/// is the owner, as for any run it sends; the run is its own request.
func policyRefusalHere(
    _ run: CrowSessionRun, settings: MachineDispatchSettings, machineID: String,
    destination d: DispatchDestination, config: AppConfig, placement: DispatchPlacement,
    installedAgents: [String], startsLastHour: Int
) -> String? {
    var asSent = run
    asSent.hasInput = true
    asSent.requestedBy = "sender"
    asSent.source = MachineDispatchPolicy.interactiveSource
    let context = DispatchPolicyContext(
        machineID: machineID, settings: settings, userID: "sender", destinationWorkspaces: d.workspaces,
        config: config, placement: placement, installedAgents: installedAgents, startsLastHour: startsLastHour)
    if case .refuse(_, let reason) = MachineDispatchPolicy.decide(asSent, context: context) { return reason }
    return nil
}

/// A value as compact JSON text, as Corveil passes a run's `autonomy` on.
private func jsonText(_ value: String) -> String? {
    (try? JSONSerialization.data(withJSONObject: value, options: [.fragmentsAllowed]))
        .flatMap { String(data: $0, encoding: .utf8) }
}

/// The machines `crow dispatch` may send to (crow#1832): every machine the
/// workspace's gateway lists, all reached through Corveil. This machine is
/// one of them only as far as its own opt-in takes the run, and is scored
/// from a sample taken now (or `here`, built by the caller with route
/// `.dispatch`, so `crow machines list --mode work` scores what dispatch does).
func dispatchCandidates(
    picker: MachineHostPicker, rows: [[String: Any]], config: AppConfig, here prebuilt: MachineCandidate? = nil
) -> [MachineCandidate] {
    let record = picker.identity.current()
    let me = record.machineID.lowercased()
    var list: [MachineCandidate] = []
    var sawThis = false
    for row in rows {
        if (row["machine_uid"] as? String)?.lowercased() == me {
            guard !sawThis else { continue }
            sawThis = true
            var here = prebuilt ?? picker.thisMachine(route: .dispatch, config: config)
            // As Corveil registered it: the run is addressed to that id.
            if let uid = row["machine_uid"] as? String { here.machineUID = uid }
            here.online = jsonBool(row["online"]) ?? false
            list.append(here)
        } else if let candidate = picker.candidate(fromRow: row, record: record) {
            list.append(candidate)
        }
    }
    // This machine first, so it wins a tie, as in New.
    return list.filter(\.isThisMachine) + list.filter { !$0.isThisMachine }
}
