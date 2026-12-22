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
///   Corveil.
/// - `dispatch-send` (write, `crow dispatch`): queue a session for one of
///   them. Local-only: it spends the Corveil key.
/// - `dispatch-get` (read, `crow dispatch-status`): a queued run's state.
func makeMachineDispatchHandlers(
    identity: MachineIdentityStore = .shared,
    service: MachineDispatchService?,
    devRoot: String,
    transport: any MachineHeartbeatTransport = URLSessionHeartbeatTransport(),
    loadConfig: @escaping @Sendable (String) -> AppConfig? = { ConfigStore.loadConfig(devRoot: $0) },
    resolveSecret: @escaping @Sendable (String) -> String? = { GatewayResolver.opRead($0) },
    defaultLabel: @escaping @Sendable () -> String = { MachineHost.shortHostName() },
    now: @escaping @Sendable () -> Date = { Date() }
) -> [String: CommandRouter.Handler] {
    // `crow dispatch` asks `dispatch-get` every 5 s while it waits, and each
    // call needs every uploading workspace's key.
    let secrets = DispatchSecretCache(resolve: resolveSecret, now: now)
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

    /// The destinations as the heartbeat sends to them: an uploading
    /// workspace's Corveil gateway. `unresolved` is true when a workspace's
    /// `op://` key didn't resolve, so its gateway is missing from the list.
    @Sendable func destinations() throws -> (list: [MachineHeartbeatService.Destination], unresolved: Bool) {
        guard let config = loadConfig(devRoot) else {
            throw RPCError.applicationError("config.json couldn't be read")
        }
        let (list, unresolved) = MachineHeartbeatService.destinations(
            in: config, resolveSecret: secrets.resolveSecret)
        guard !list.isEmpty else {
            throw RPCError.applicationError(unresolved
                ? "No Corveil key could be read: a workspace's key is an op:// reference that didn't resolve "
                    + "(is 1Password unlocked?)."
                : "No workspace uploads session logs to a Corveil gateway, so Crow has no Corveil key to use. "
                    + "Turn on session-log upload for a workspace on a Corveil gateway.")
        }
        return (list, unresolved)
    }

    @Sendable func perform(_ request: URLRequest?, _ d: MachineHeartbeatService.Destination) async throws
        -> CorveilReply {
        guard let request else {
            throw RPCError.applicationError("the gateway's base URL is not an http(s) URL")
        }
        do {
            let (status, body) = try await transport.perform(request)
            return CorveilReply(status: status, body: body)
        } catch {
            throw RPCError.applicationError(
                "\(d.baseURL) didn't answer: \(MachineHeartbeatService.describe(error))")
        }
    }

    @Sendable func corveilError(_ reply: CorveilReply, _ d: MachineHeartbeatService.Destination) -> RPCError {
        let text = MachineHeartbeat.redacting(reply.errorText, [d.apiKey])
        if reply.featureDisabled {
            return .applicationError("Corveil's dispatch is off for this org (\(text))")
        }
        return .applicationError("\(d.baseURL) answered \(text)")
    }

    /// The owner's machines from one destination.
    @Sendable func machines(_ d: MachineHeartbeatService.Destination) async throws -> [[String: Any]] {
        let reply = try await perform(CorveilDispatchAPI.machines(baseURL: d.baseURL, apiKey: d.apiKey), d)
        guard reply.ok else { throw corveilError(reply, d) }
        let object = try? JSONSerialization.jsonObject(with: reply.body) as? [String: Any]
        return (object?["machines"] as? [Any])?.compactMap { $0 as? [String: Any] } ?? []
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
                let (dests, _) = MachineHeartbeatService.destinations(in: config, resolveSecret: secrets.resolveSecret)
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

        "machines-list": { _ in
            try await mapRPCError {
                let me = identity.current().machineID.lowercased()
                var rows: [JSONValue] = []
                var errors: [JSONValue] = []
                let (list, unresolved) = try destinations()
                for d in list {
                    do {
                        for m in try await machines(d) {
                            rows.append(machineRowJSON(m, baseURL: d.baseURL, thisMachineID: me))
                        }
                    } catch let error as RPCError {
                        errors.append(.object(["base_url": .string(d.baseURL), "error": .string(error.localizedDescription)]))
                    }
                }
                var out: [String: JSONValue] = ["machines": .array(rows), "errors": .array(errors)]
                if unresolved {
                    out["warning"] = .string("a workspace's Corveil key is an op:// reference that didn't resolve, "
                        + "so the machines on its gateway aren't listed")
                }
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
                let autonomy = params["autonomy"]?.stringValue.flatMap { $0.isEmpty ? nil : $0 }
                if let autonomy {
                    guard SessionAutonomy(argument: autonomy) != nil else {
                        throw RPCError.invalidParams("autonomy must be full-send or full-stop")
                    }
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
                let host = params["host"]?.stringValue?.trimmingCharacters(in: .whitespaces) ?? "auto"
                let target: String
                if host.isEmpty || host.lowercased() == "auto" {
                    target = "auto"
                } else {
                    // A machine id or a label, looked up among the machines
                    // registered on this gateway. The target is sent as
                    // Corveil stores the id, which it matches by exact text:
                    // an id typed in another case still reaches the machine.
                    let isID = UUID(uuidString: host) != nil
                    let matches = try await machines(d).filter { machine in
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
                let reply = try await perform(
                    CorveilDispatchAPI.enqueue(baseURL: d.baseURL, apiKey: d.apiKey, body: body), d)
                guard reply.ok else { throw corveilError(reply, d) }
                var out = (try? JSONSerialization.jsonObject(with: reply.body) as? [String: Any])
                    .map(dispatchJSONObject) ?? [:]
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
                // Every destination is asked until one knows the run: a
                // gateway that doesn't answer is remembered, not the end, so
                // one org's outage can't hide a run another org holds.
                var lastError: RPCError?
                let (list, unresolved) = try destinations()
                for d in list {
                    let reply: CorveilReply
                    do {
                        reply = try await perform(
                            CorveilDispatchAPI.getRun(baseURL: d.baseURL, apiKey: d.apiKey, runID: runID), d)
                    } catch let error as RPCError {
                        lastError = error
                        continue
                    }
                    if reply.status == 404 { continue }
                    guard reply.ok, let object = try? JSONSerialization.jsonObject(with: reply.body) as? [String: Any]
                    else {
                        lastError = corveilError(reply, d)
                        continue
                    }
                    var out: [String: JSONValue] = [
                        "run_id": .string(runID.lowercased()), "base_url": .string(d.baseURL),
                    ]
                    for key in ["status", "output", "error", "expires_at", "created_at", "attempts"] {
                        if let value = object[key] { out[key] = dispatchJSONValue(value) }
                    }
                    if let claim = object["claim"] as? [String: Any], let worker = claim["worker_id"] as? String {
                        out["worker_id"] = .string(worker)
                    }
                    return out
                }
                throw lastError ?? RPCError.applicationError("no Corveil destination knows run \(runID)" + (unresolved
                    ? " (a workspace's Corveil key is an op:// reference that didn't resolve, so its gateway wasn't asked)"
                    : ""))
            }
        },
    ]
}

/// Where `dispatch-send` queues a run for `workspace`: the workspace as
/// configured here, and its own gateway's destination (ADR 0020: one key per
/// workspace). Never another gateway's, so a workspace's name and prompt only
/// go to its own org's Corveil. Throws, saying why, when the workspace isn't
/// configured here or its gateway can't be used; nothing is sent then.
func dispatchSendDestination(
    workspace name: String, config: AppConfig, resolveSecret: (String) -> String?
) throws -> (workspace: String, destination: MachineHeartbeatService.Destination) {
    guard let workspace = config.workspaces.first(where: { $0.name == name })
        ?? config.workspaces.first(where: { $0.name.caseInsensitiveCompare(name) == .orderedSame }) else {
        throw RPCError.invalidParams("workspace \(name) isn't configured on this machine, so Crow can't tell which "
            + "Corveil gateway it belongs to. Nothing was sent.")
    }
    let (list, _) = MachineHeartbeatService.destinations(in: config, resolveSecret: resolveSecret)
    if let d = list.first(where: { $0.workspaces.contains(workspace.name) }) { return (workspace.name, d) }
    let why: String
    if let gateway = workspace.gateway, !gateway.baseURL.trimmingCharacters(in: .whitespaces).isEmpty {
        if !workspace.uploadSessionLogs {
            why = "doesn't upload session logs to its Corveil gateway, so Crow has no Corveil key for it here "
                + "(turn on session-log upload for it)"
        } else if MachineHeartbeatService.hasKeyReference(gateway) {
            why = "names its Corveil key by an op:// reference that didn't resolve (is 1Password unlocked?)"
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

/// `op://` reads for the dispatch RPCs, kept a few minutes. `crow dispatch`
/// asks `dispatch-get` every 5 s while it waits, and each call needs every
/// uploading workspace's key: without this, a 15-minute wait would run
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
