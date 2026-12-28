import CrowCore
import CrowEngine
import CrowIPC
import CrowPersistence
import Foundation

/// This machine's identity (crow#1821): `machine-get` (`crow machine show`)
/// and `machine-set-label` (`crow machine label`); whether it stays up
/// (crow#1832): `machine-set` (`crow machine set --always-on`); and its live-state push
/// (crow#1825): `machine-fleet-preview` (`crow machine fleet-preview`).
///
/// `machine-get` is un-gated: it carries no secret (destinations are named by
/// base URL and workspaces, never by key), and Settings → Integrations shows
/// it to any signed-in browser. `machine-set-label` is local-only, like the
/// Corveil connection verbs (`RPCWebSocketHandler.localOnlyDenial`): it changes
/// what this machine calls itself in Corveil. `machine-set` is local-only for
/// the same reason: it changes what the heartbeat says about this machine.
/// `machine-fleet-preview` is
/// local-only too: it may read the gateway keys (`op read`) to group the
/// workspaces into destinations. None is exported over MCP.
func makeMachineHandlers(
    identity: MachineIdentityStore = .shared,
    heartbeat: MachineHeartbeatService?,
    fleet: FleetPushService? = nil,
    devRoot: String,
    defaultLabel: @escaping @Sendable () -> String = { MachineHost.shortHostName() },
    defaultAlwaysOn: @escaping @Sendable () -> Bool = { !MachineHost.hasBattery() },
    loadConfig: @escaping @Sendable (String) -> AppConfig? = { ConfigStore.loadConfig(devRoot: $0) }
) -> [String: CommandRouter.Handler] {
    @Sendable func status() async -> [String: JSONValue] {
        let config = loadConfig(devRoot)
        return await machineStatusJSON(
            identity: identity, heartbeat: heartbeat, defaultLabel: defaultLabel(),
            flagOn: config.map { ExperimentFlags.isOn(.machinesIdentity, in: $0) } ?? false,
            fleet: fleet, fleetOn: config.map(FleetPush.isOn(in:)) ?? false,
            defaultAlwaysOn: defaultAlwaysOn())
    }
    return [
        "machine-get": { _ in await status() },
        // What the next live-state push to one destination would send
        // (crow#1825), built now and not sent. `body` is the exact JSON.
        "machine-fleet-preview": { params in
            try await mapRPCError {
                guard let fleet else {
                    throw RPCError.applicationError("This crowd has no live-state push")
                }
                func optionalString(_ key: String) throws -> String? {
                    switch params[key] {
                    case nil, .null?: return nil
                    case .string(let s)?: return s
                    default: throw RPCError.invalidParams("\(key) must be a string")
                    }
                }
                let preview: FleetPushService.Preview
                do {
                    preview = try await fleet.preview(
                        baseURL: try optionalString("destination"), workspace: try optionalString("workspace"))
                } catch let error as FleetPushService.PreviewError {
                    throw RPCError.applicationError(error.message)
                }
                return [
                    "base_url": .string(preview.baseURL),
                    "workspaces": .array(preview.workspaces.map(JSONValue.string)),
                    "flag": .object([
                        "key": .string(ExperimentSpec.machinesFleet.key),
                        "on": .bool(preview.flagOn),
                    ]),
                    "bytes": .int(preview.fitted.data.count),
                    "session_count": .int(preview.fitted.sessionCount),
                    "dropped_content": .bool(preview.fitted.droppedContent),
                    "dropped_sections": .bool(preview.fitted.droppedSections),
                    "dropped_sessions": .int(preview.fitted.droppedSessions),
                    "body": .object(preview.fitted.body),
                ]
            }
        },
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
        // Whether this machine stays up (crow#1832): the heartbeat's
        // `always_on`, which the picker prefers. `always_on` true or false
        // overrides the battery rule; null goes back to it.
        "machine-set": { params in
            try await mapRPCError {
                let value: Bool?
                switch params["always_on"] {
                case .bool(let b)?: value = b
                case .null?: value = nil
                case .string(let s)? where s.lowercased() == "auto": value = nil
                case nil: throw RPCError.invalidParams("always_on is required: true, false, or null for the battery rule")
                default: throw RPCError.invalidParams("always_on must be true, false or null")
                }
                try identity.setAlwaysOn(value)
                CrowLog.automation("machine: always_on " + (value.map { $0 ? "set on" : "set off" } ?? "follows the battery"))
                return await status()
            }
        },
    ]
}

/// `crow machine show`'s JSON. The heartbeat's destinations only while the
/// flag is on: off, crowd sends nothing, and the list is empty. The same for
/// `fleet`, the live-state push's destinations (crow#1825).
func machineStatusJSON(
    identity: MachineIdentityStore, heartbeat: MachineHeartbeatService?, defaultLabel: String, flagOn: Bool,
    fleet: FleetPushService? = nil, fleetOn: Bool = false, defaultAlwaysOn: Bool = false
) async -> [String: JSONValue] {
    let record = identity.current()
    let destinations = flagOn ? (await heartbeat?.statuses() ?? []) : []
    let fleetDestinations = fleetOn ? (await fleet?.statuses() ?? []) : []
    func date(_ d: Date?) -> JSONValue { d.map { .string(machineISOString($0)) } ?? .null }
    return [
        "machine_id": .string(record.machineID),
        "label": .string(MachineIdentity.effectiveLabel(record, defaultLabel: defaultLabel)),
        // `host_name` when no label was set: the label follows the host name.
        "label_source": .string(record.label == nil ? "host_name" : "custom"),
        // What the heartbeat says (crow#1832): `crow machine set --always-on`,
        // else true when the machine has no battery.
        "always_on": .bool(record.alwaysOn ?? defaultAlwaysOn),
        "always_on_source": .string(record.alwaysOn == nil ? "battery" : "custom"),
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
        "fleet": .object([
            "flag": .object([
                "key": .string(ExperimentSpec.machinesFleet.key),
                "on": .bool(fleetOn),
            ]),
            "debounce_seconds": .int(Int(FleetPush.debounce)),
            "keep_alive_seconds": .int(Int(FleetPush.keepAlive)),
            "destinations": .array(fleetDestinations.map { d in
                .object([
                    "base_url": .string(d.baseURL),
                    "workspaces": .array(d.workspaces.map { .string($0) }),
                    "last_ok_at": date(d.lastOKAt),
                    "last_attempt_at": date(d.lastAttemptAt),
                    "last_error": d.lastError.map { .string($0) } ?? .null,
                    "consecutive_failures": .int(d.consecutiveFailures),
                    "next_attempt_at": date(d.nextAttemptAt),
                    "paused": d.paused.map { .string($0) } ?? .null,
                    "sessions_sent": d.sessionsSent.map { .int($0) } ?? .null,
                    "content_dropped": .bool(d.contentDropped),
                ])
            }),
        ]),
    ]
}

/// ISO 8601 with fractional seconds dropped, UTC: `2026-12-20T15:42:00Z`.
func machineISOString(_ date: Date) -> String {
    let formatter = ISO8601DateFormatter()
    formatter.formatOptions = [.withInternetDateTime]
    return formatter.string(from: date)
}
