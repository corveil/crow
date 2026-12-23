import CrowCore
import CrowEngine
import CrowIPC
import CrowPersistence
import Foundation

/// Trial flags' verbs (crow#1810): `flag-list` (`crow flag list`), `flag-set`
/// (`crow flag on|off|clear`) and `flag-verdict` (`crow flag verdict`). The
/// flags are defined in code (``ExperimentRegistry``); their state lives in
/// `AppConfig.experiments`, and per-session overrides on `Session`.
///
/// Not gated in `RPCWebSocketHandler.localOnlyDenial`: no secrets, and
/// Settings → Experimental → Trials toggles them from any signed-in browser.
/// Not exported over MCP.
///
/// `specs` and `now` are injectable so tests run against
/// `ExperimentRegistry.testSpecs` and a fixed clock.
func makeFlagHandlers(
    appState: AppState,
    store: JSONStore,
    devRoot: String,
    specs: [ExperimentSpec] = ExperimentRegistry.all,
    now: @escaping @Sendable () -> Date = { Date() }
) -> [String: CommandRouter.Handler] {
    /// The registered spec named by `key`, or an `invalidParams` that lists
    /// the known keys.
    @Sendable func requireSpec(_ params: [String: JSONValue]) throws -> ExperimentSpec {
        guard let key = params["key"]?.stringValue?.trimmingCharacters(in: .whitespaces), !key.isEmpty else {
            throw RPCError.invalidParams("key (the flag's key) is required")
        }
        return try refusing { try ExperimentFlags.spec(key, in: specs) }
    }

    /// One flag's status, as `flag-list` prints it, read after a write.
    @Sendable func status(of spec: ExperimentSpec) async -> JSONValue {
        let config = ConfigStore.loadConfig(devRoot: devRoot) ?? AppConfig()
        let sessions = await MainActor.run { appState.sessions }
        return flagJSON(ExperimentFlags.status(of: spec, in: config, sessions: sessions, now: now()))
    }

    /// After a global change: second-PR offers (crow#1833) exist only while
    /// `threads.children` is on, so turning it off takes them away now, not
    /// at the next poll.
    @Sendable func dropPROffersUnlessTrialOn() async {
        let config = ConfigStore.loadConfig(devRoot: devRoot) ?? AppConfig()
        await MainActor.run { SecondPROffers.dropUnlessTrialOn(config, appState: appState) }
    }

    let handlers: [String: CommandRouter.Handler] = [
        "flag-list": { _ in
            let (config, readable) = loadConfigReportingReadability(devRoot: devRoot)
            let sessions = await MainActor.run { appState.sessions }
            let at = now()
            let statuses = ExperimentFlags.statuses(specs, in: config, sessions: sessions, now: at)
            return [
                "now": .string(ExperimentFlags.isoString(at)),
                "flags": .array(statuses.map(flagJSON)),
                "waiting": .int(statuses.filter(\.waiting).count),
                "needs_verdict": .int(statuses.filter { $0.phase == .needsVerdict }.count),
                // False: config.json exists but won't decode, so every flag
                // reads as off here whatever the file says (CROW-813).
                "config_readable": .bool(readable),
            ]
        },
        "flag-set": { params in
            try await mapRPCError {
                let spec = try requireSpec(params)
                let clear = try SettingsRPC.patchBool(params, "clear") ?? false
                let enabled = try SettingsRPC.patchBool(params, "enabled")
                if !clear, enabled == nil {
                    throw RPCError.invalidParams("enabled (true or false) is required")
                }
                let days: Int?
                switch params["days"] {
                case nil, .null?: days = nil
                case .int(let n)?: days = n
                default: throw RPCError.invalidParams("days must be a whole number of days")
                }

                if let rawSession = params["session_id"], rawSession != .null {
                    // A per-session override: the session's own value, or
                    // none (`clear`), so it follows the global state again.
                    guard let idString = rawSession.stringValue, let id = UUID(uuidString: idString) else {
                        throw RPCError.invalidParams("session_id must be a session UUID")
                    }
                    guard days == nil else {
                        throw RPCError.invalidParams("days starts a global trial; a session override has none")
                    }
                    let value: Bool? = clear ? nil : enabled
                    let config = ConfigStore.loadConfig(devRoot: devRoot) ?? AppConfig()
                    try refusing { try ExperimentFlags.validateOverride(spec, on: value, in: config) }
                    try await MainActor.run {
                        guard let index = appState.sessions.firstIndex(where: { $0.id == id }) else {
                            throw RPCError.applicationError("Session not found")
                        }
                        appState.sessions[index].setExperimentOverride(spec.key, value)
                        store.mutate { data in
                            if let i = data.sessions.firstIndex(where: { $0.id == id }) {
                                data.sessions[i].setExperimentOverride(spec.key, value)
                            }
                        }
                    }
                    CrowLog.automation("flag: \(spec.key) session \(id.uuidString) override=\(value.map(String.init) ?? "none")")
                } else {
                    guard !clear else {
                        throw RPCError.invalidParams("clear removes one session's override: it needs session_id")
                    }
                    if enabled == true {
                        let length = days ?? ExperimentFlags.defaultDays
                        try mutateConfig(devRoot: devRoot) { config in
                            try refusing { try ExperimentFlags.startTrial(spec, days: length, now: now(), in: &config) }
                        }
                        CrowLog.automation("flag: \(spec.key) trial started for \(length) days")
                    } else {
                        guard days == nil else {
                            throw RPCError.invalidParams("days sets a trial's length: turning a flag off takes none")
                        }
                        try mutateConfig(devRoot: devRoot) { ExperimentFlags.turnOff(spec, in: &$0) }
                        CrowLog.automation("flag: \(spec.key) off")
                    }
                    await dropPROffersUnlessTrialOn()
                }
                return ["flag": await status(of: spec), "restart_required": .bool(false)]
            }
        },
        "flag-verdict": { params in
            try await mapRPCError {
                let spec = try requireSpec(params)
                guard let raw = params["verdict"]?.stringValue,
                      let verdict = ExperimentVerdict(rawValue: raw.lowercased()) else {
                    throw RPCError.invalidParams("verdict must be keep or kill")
                }
                let note = params["note"]?.stringValue
                if let note, note.count > maxVerdictNoteLength {
                    throw RPCError.invalidParams("note is at most \(maxVerdictNoteLength) characters")
                }
                let by = params["by"]?.stringValue
                try mutateConfig(devRoot: devRoot) { config in
                    let who = by ?? defaultVerdictBy(config)
                    try refusing {
                        try ExperimentFlags.recordVerdict(verdict, on: spec, by: who, note: note, now: now(), in: &config)
                    }
                }
                CrowLog.automation("flag: \(spec.key) verdict \(verdict.rawValue)")
                await dropPROffersUnlessTrialOn()
                return ["flag": await status(of: spec)]
            }
        },
    ]
    return handlers
}

/// How long a verdict's note may be. It travels to Corveil as a property.
let maxVerdictNoteLength = 2000

/// Who gave a verdict when the caller didn't say: the connected Corveil
/// user's name, so the Decision `/crow-record-decisions` writes can link to
/// their Person, else this machine's user.
func defaultVerdictBy(_ config: AppConfig) -> String? {
    if let name = config.corveilConnection?.connectedUser.name.trimmingCharacters(in: .whitespaces),
       !name.isEmpty {
        return name
    }
    let full = NSFullUserName().trimmingCharacters(in: .whitespaces)
    return full.isEmpty ? NSUserName() : full
}

/// A refused flag change (unknown key, days out of range, wrong scope, no
/// trial) is the caller's mistake: `invalidParams`, with the reason.
private func refusing<T>(_ body: () throws -> T) throws -> T {
    do {
        return try body()
    } catch let error as ExperimentChangeError {
        throw RPCError.invalidParams(error.errorDescription ?? "\(error)")
    }
}

/// One flag as `crow flag list` prints it. Dates are ISO 8601 UTC, and are
/// null while the flag is off.
func flagJSON(_ status: ExperimentFlags.Status) -> JSONValue {
    let spec = status.spec
    let state = status.state
    let running = status.phase != .off
    func date(_ value: Date?) -> JSONValue {
        guard running, let value else { return .null }
        return .string(ExperimentFlags.isoString(value))
    }
    func text(_ value: String?) -> JSONValue { value.map(JSONValue.string) ?? .null }
    return .object([
        "key": .string(spec.key),
        "summary": .string(spec.summary),
        "owner": .string(spec.owner),
        "metric": .string(spec.metric),
        "scope": .string(spec.scope.rawValue),
        "issue": .int(spec.issue),
        "issue_url": .string(spec.issueURL),
        "state": .string(status.phase.rawValue),
        "enabled": .bool([.on, .needsVerdict, .kept].contains(status.phase)),
        "started_at": date(state.startedAt),
        "expires_at": date(state.expiresAt),
        "days_left": status.daysLeft.map(JSONValue.int) ?? .null,
        "expiring_soon": .bool(status.expiringSoon),
        "waiting": .bool(status.waiting),
        "verdict": text(state.verdict?.rawValue),
        "verdict_at": date(state.verdictAt),
        "verdict_by": text(running ? state.verdictBy : nil),
        "note": text(running ? state.note : nil),
        "overrides": .array(status.overrides.map { override in
            .object([
                "session_id": .string(override.sessionID.uuidString),
                "session_name": .string(override.sessionName),
                "on": .bool(override.on),
            ])
        }),
        // Verdicts on earlier trials that a restart or `off` replaced, oldest
        // first: /crow-record-decisions records each one like the current one.
        "earlier_verdicts": .array(state.earlierVerdicts.map { past in
            .object([
                "started_at": .string(ExperimentFlags.isoString(past.startedAt)),
                "expires_at": past.expiresAt.map { .string(ExperimentFlags.isoString($0)) } ?? .null,
                "verdict": .string(past.verdict.rawValue),
                "verdict_at": .string(ExperimentFlags.isoString(past.verdictAt)),
                "verdict_by": text(past.verdictBy),
                "note": text(past.note),
            ])
        }),
    ])
}

/// `flags` on `list-sessions` (crow#1819): each registered global-scope trial
/// flag's key and whether it is on, read through ``ExperimentFlags/isOn(_:session:in:)``.
/// The web client gates the sidebar's `threads.inbox` behavior on it, so
/// `crow flag on|off` shows within one poll, with no reload. Per-session flags
/// aren't listed: their value depends on the session, not the sidebar. An
/// unreadable config reads every flag as off, as `flag-list` does.
func globalFlagsJSON(_ config: AppConfig?, specs: [ExperimentSpec] = ExperimentRegistry.all) -> JSONValue {
    let config = config ?? AppConfig()
    var flags: [String: JSONValue] = [:]
    for spec in specs where spec.scope == .global {
        flags[spec.key] = .bool(ExperimentFlags.isOn(spec, in: config))
    }
    return .object(flags)
}
