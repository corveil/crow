import CrowCore
import CrowEngine
import CrowIPC
import CrowPersistence
import Foundation

/// This machine's identity (crow#1821): `machine-get` (`crow machine show`)
/// and `machine-set-label` (`crow machine label`).
///
/// `machine-get` is un-gated: it carries no secret (destinations are named by
/// base URL and workspaces, never by key), and Settings → Integrations shows
/// it to any signed-in browser. `machine-set-label` is local-only, like the
/// Corveil connection verbs (`RPCWebSocketHandler.localOnlyDenial`): it changes
/// what this machine calls itself in Corveil. Neither is exported over MCP.
func makeMachineHandlers(
    identity: MachineIdentityStore = .shared,
    heartbeat: MachineHeartbeatService?,
    devRoot: String,
    defaultLabel: @escaping @Sendable () -> String = { MachineHost.shortHostName() },
    loadConfig: @escaping @Sendable (String) -> AppConfig? = { ConfigStore.loadConfig(devRoot: $0) }
) -> [String: CommandRouter.Handler] {
    @Sendable func status() async -> [String: JSONValue] {
        await machineStatusJSON(
            identity: identity, heartbeat: heartbeat, defaultLabel: defaultLabel(),
            flagOn: loadConfig(devRoot).map { ExperimentFlags.isOn(.machinesIdentity, in: $0) } ?? false)
    }
    return [
        "machine-get": { _ in await status() },
        "machine-set-label": { params in
            try await mapRPCError {
                let raw: String?
                switch params["label"] {
                case .string(let s)?: raw = s
                case .null?: raw = nil
                case nil: throw RPCError.invalidParams("label is required: a name, or null to go back to the host name")
                default: throw RPCError.invalidParams("label must be a string or null")
                }
                do {
                    try identity.setLabel(raw)
                } catch let error as MachineIdentity.LabelError {
                    throw RPCError.invalidParams(error.description)
                }
                CrowLog.automation("machine: label \(identity.current().label == nil ? "cleared" : "set")")
                return await status()
            }
        },
    ]
}

/// `crow machine show`'s JSON. The heartbeat's destinations only while the
/// flag is on: off, crowd sends nothing, and the list is empty.
func machineStatusJSON(
    identity: MachineIdentityStore, heartbeat: MachineHeartbeatService?, defaultLabel: String, flagOn: Bool
) async -> [String: JSONValue] {
    let record = identity.current()
    let destinations = flagOn ? (await heartbeat?.statuses() ?? []) : []
    func date(_ d: Date?) -> JSONValue { d.map { .string(machineISOString($0)) } ?? .null }
    return [
        "machine_id": .string(record.machineID),
        "label": .string(MachineIdentity.effectiveLabel(record, defaultLabel: defaultLabel)),
        // `host_name` when no label was set: the label follows the host name.
        "label_source": .string(record.label == nil ? "host_name" : "custom"),
        "flag": .object([
            "key": .string(ExperimentSpec.machinesIdentity.key),
            "on": .bool(flagOn),
        ]),
        "interval_seconds": .int(Int(MachineHeartbeat.interval)),
        "destinations": .array(destinations.map { d in
            .object([
                "base_url": .string(d.baseURL),
                "workspaces": .array(d.workspaces.map { .string($0) }),
                "last_ok_at": date(d.lastOKAt),
                "last_attempt_at": date(d.lastAttemptAt),
                "last_error": d.lastError.map { .string($0) } ?? .null,
                "consecutive_failures": .int(d.consecutiveFailures),
                "next_attempt_at": date(d.nextAttemptAt),
                "paused": d.paused.map { .string($0) } ?? .null,
            ])
        }),
    ]
}

/// ISO 8601 with fractional seconds dropped, UTC: `2026-12-20T15:42:00Z`.
func machineISOString(_ date: Date) -> String {
    let formatter = ISO8601DateFormatter()
    formatter.formatOptions = [.withInternetDateTime]
    return formatter.string(from: date)
}
