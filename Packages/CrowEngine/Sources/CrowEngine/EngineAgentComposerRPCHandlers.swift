import CrowCore
import CrowIPC
import CrowPersistence
import Foundation

/// The SDK session view's composer (crow#1631): the message queue crowd holds
/// for each SDK session (`queue-list`, `queue-remove`, `queue-send-now`), and
/// the model, effort and permission mode it runs with (`get-agent-options`,
/// `set-agent-options`). `send` (mode `queue`) adds to the queue; `interrupt`
/// holds it. `warm-agent` is the page saying that the operator types. All six
/// are operator verbs: none has an MCP tool.
@MainActor
func makeEngineAgentComposerHandlers(
    appState: AppState,
    store: JSONStore,
    queue: AgentMessageQueue,
    runtime: (any AgentRuntimeControl)?
) -> [String: CommandRouter.Handler] {
    let handlers: [String: CommandRouter.Handler] = [
        "queue-list": { @Sendable params in
            let sessionID = try parseComposerSession(params)
            return try await MainActor.run {
                _ = try sdkSessionForComposer(sessionID, appState: appState, verb: "the message queue")
                return AgentMessageQueue.json(queue.state(sessionID), sessionID: sessionID)
            }
        },

        "queue-remove": { @Sendable params in
            let sessionID = try parseComposerSession(params)
            let id = try parseQueueEntryID(params["id"], required: true)!
            return try await MainActor.run {
                let removed: AgentQueuedMessage?
                do { removed = try queue.remove(sessionID: sessionID, id: id) } catch let error as AgentInputError {
                    throw RPCError.applicationError(error.localizedDescription)
                }
                var out = AgentMessageQueue.json(queue.state(sessionID), sessionID: sessionID)
                out["removed"] = .bool(removed != nil)
                // "Edit in the composer" puts this back in the composer.
                if let removed {
                    out["entry"] = .object([
                        "id": .string(removed.id.uuidString.lowercased()),
                        "text": .string(removed.text),
                        "attachments": .array(removed.attachments.map { .string($0) }),
                    ])
                }
                return out
            }
        },

        "queue-send-now": { @Sendable params in
            let sessionID = try parseComposerSession(params)
            let id = try parseQueueEntryID(params["id"], required: false)
            let outcome: AgentQueueSendOutcome
            do { outcome = try await queue.sendNow(sessionID: sessionID, id: id) } catch let error as AgentInputError {
                throw RPCError.applicationError(error.localizedDescription)
            }
            return await MainActor.run {
                var out = AgentMessageQueue.json(queue.state(sessionID), sessionID: sessionID)
                switch outcome {
                case .sent(let entry, let mode):
                    out["sent"] = .bool(true)
                    out["sent_id"] = .string(entry.id.uuidString.lowercased())
                    out["mode"] = .string(mode.rawValue)
                case .notQueued:
                    // Sent or removed already: a repeat is a no-op.
                    out["sent"] = .bool(false)
                }
                return out
            }
        },

        "get-agent-options": { @Sendable params in
            let sessionID = try parseComposerSession(params)
            let session = try await MainActor.run {
                try sdkSessionForComposer(sessionID, appState: appState, verb: "agent options")
            }
            let info = runtime?.runnerInfo(session: sessionID) ?? .stopped
            // This session's own list ("live"), read from its runner when it
            // runs; else the list another runner of the same agent reported
            // last ("cached"), to show until this one's is known.
            var source = "none"
            var catalog = await sessionAgentCatalog(sessionID, runtime: runtime, refresh: true)
            if catalog != nil {
                source = "live"
            } else if let shared = runtime?.latestCatalog(agent: session.agentKind) {
                // Its models only: the model and effort it names are another
                // session's.
                catalog = AgentRuntimeCatalog(models: shared.models)
                source = "cached"
            }
            let (coderAuto, managerAuto, withoutAsking) = await MainActor.run {
                (appState.coderViewAutoPermissionMode, appState.managerAutoPermissionMode,
                 appState.runsWithoutAsking(session))
            }
            return agentOptionsJSON(
                session: session, info: info, catalog: catalog, source: source, coderAuto: coderAuto,
                managerAuto: managerAuto, withoutAsking: withoutAsking)
        },

        // The operator types in the composer's box. Answers at once, with
        // whether a parked agent is being started for the message, or kept up.
        "warm-agent": { @Sendable params in
            let sessionID = try parseComposerSession(params)
            return try await MainActor.run {
                do {
                    return ["warming": .bool(try queue.router.operatorIsTyping(sessionID: sessionID) != nil)]
                } catch {
                    throw RPCError.applicationError(error.localizedDescription)
                }
            }
        },

        "set-agent-options": { @Sendable params in
            let sessionID = try parseComposerSession(params)
            let commandID = (params["command_id"]?.stringValue).flatMap { $0.isEmpty ? nil : $0 }
                ?? "options-\(UUID().uuidString.lowercased())"
            let session = try await MainActor.run {
                try sdkSessionForComposer(sessionID, appState: appState, verb: "agent options")
            }
            // Checked against the session's harness (crow#1872).
            let withoutAsking = await MainActor.run { appState.runsWithoutAsking(session) }
            var change = try parseAgentOptionsChange(params, agent: session.agentKind, withoutAsking: withoutAsking)
            // Checked against the models this session's Claude Code offers,
            // read from its runner when it runs. Another session's list never
            // refuses: its Claude Code may offer other models.
            let catalog = await sessionAgentCatalog(sessionID, runtime: runtime, refresh: change.ultracode != nil)
            if change.ultracode != nil,
               !(runtime?.runnerInfo(session: sessionID).acceptsLiveOptions ?? false) || catalog?.ultracode == nil {
                throw RPCError.applicationError(
                    "This session can't change ultracode now: it needs a running Claude Code session whose version has it.")
            }
            let setsModel = change.model.map { !$0.isEmpty } ?? false
            let setsEffort = change.effort.map { !$0.isEmpty } ?? false
            // Auto needs the list only where it depends on the model.
            let autoPerModel = AgentComposerOptions.autoModePerModel(for: session.agentKind)
            let setsAuto = change.permissionMode == "auto" && autoPerModel
            let unchecked = catalog == nil && (setsModel || setsEffort || setsAuto)
            // The model the session ends on: the one given, Claude Code's
            // default (its `default` row, when the list has one), or its own.
            let model: String? = change.model.map { $0.isEmpty ? AgentComposerOptions.defaultChoice : $0 }
                ?? session.currentAgentModel ?? catalog?.model ?? AgentComposerOptions.defaultChoice
            if let id = change.model, !id.isEmpty, let catalog, !catalog.models.isEmpty, catalog.model(id) == nil {
                throw RPCError.invalidParams(
                    "Unknown model \(id). Use one of: \(catalog.models.map(\.value).joined(separator: ", ")), or default.")
            }
            if let why = AgentComposerOptions.refusal(
                model: model, effort: setsEffort ? change.effort : nil, permissionMode: change.permissionMode,
                catalog: catalog, agent: session.agentKind) {
                throw RPCError.invalidParams(why)
            }
            // A new model keeps the session's effort only when this session's
            // list shows it offers that level; else the effort goes back to the
            // model's default, so no start runs a model with a level it lacks.
            var note: String?
            let modelChanges = change.model.map { ($0.isEmpty ? nil : $0) != session.currentAgentModel } ?? false
            if modelChanges, change.effort == nil, let effort = session.currentAgentEffort {
                let info = catalog?.model(model)
                if info?.supportedEffortLevels.contains(effort) != true {
                    change.effort = ""
                    note = agentEffortResetNote(effort: effort, model: info)
                }
            }
            var receipt = AgentOptionsReceipt(applied: .nextStart, permissionMode: change.permissionMode)
            if let runtime {
                do {
                    receipt = try await runtime.setOptions(session: sessionID, options: change, commandID: commandID)
                } catch {
                    throw RPCError.applicationError(error.localizedDescription)
                }
            } else {
                // No supervisor (the app): only kept for the next start.
                await MainActor.run { persistAgentOptions(sessionID, change, appState: appState, store: store) }
            }
            let updated = await MainActor.run { appState.sessions.first { $0.id == sessionID } } ?? session
            var out: [String: JSONValue] = [
                "session_id": .string(sessionID.uuidString),
                "model": updated.currentAgentModel.map { .string($0) } ?? .null,
                "effort": updated.currentAgentEffort.map { .string($0) } ?? .null,
                "permission_mode": (receipt.permissionMode ?? updated.agentPermissionMode).map { .string($0) } ?? .null,
                "applied": .string(receipt.applied.rawValue),
                "checked": .bool(!unchecked),
            ]
            if let ultracode = change.ultracode { out["ultracode"] = .bool(ultracode) }
            if unchecked { out["warning"] = .string(agentOptionsUncheckedWarning(agent: updated.agentKind)) }
            if let note { out["note"] = .string(note) }
            return out
        },
    ]
    return handlers
}

/// What `set-agent-options` says when it couldn't check a change, naming the
/// session's own agent (crow#1872).
func agentOptionsUncheckedWarning(agent: AgentKind) -> String {
    let name = agent == .codex ? "Codex" : agent == .claudeCode ? "Claude Code"
        : AgentRuntimeEnvironment.relayAgentName(agent) ?? (agent == .antigravity ? "Antigravity" : agent.rawValue)
    return "Saved without checking: this session's \(name) isn't running, so the models, effort levels "
        + "and modes it offers aren't known yet."
}

private extension AgentRunnerInfo {
    /// A runner that hears a change now.
    var acceptsLiveOptions: Bool { state == .running && connected }
}

/// Why a model change put the session's effort back to the default.
func agentEffortResetNote(effort: String, model: AgentModelInfo?) -> String {
    guard let model else {
        return "Effort is back to the default: the effort levels this model offers aren't known yet."
    }
    if model.supportedEffortLevels.isEmpty {
        return "Effort is back to the default: \(model.displayName) takes no effort level."
    }
    return "Effort is back to the default: \(model.displayName) doesn't offer \(effort)."
}

/// The models this session's own Claude Code offers: the list its runner
/// reported, else read from the runner while it runs (a read never starts the
/// session's Claude Code). Nil when neither. `refresh` asks a runner that says
/// which model and effort are in effect again, since those change with the
/// settings files.
private func sessionAgentCatalog(
    _ sessionID: UUID, runtime: (any AgentRuntimeControl)?, refresh: Bool = false
) async -> AgentRuntimeCatalog? {
    guard let runtime else { return nil }
    let own = runtime.cachedCatalog(session: sessionID)
    if let own, !(refresh && own.reportsDefaults) { return own }
    let info = runtime.runnerInfo(session: sessionID)
    guard info.state == .running, info.connected else { return own }
    if refresh { return (try? await runtime.refreshedCatalog(session: sessionID)) ?? own }
    return try? await runtime.catalog(session: sessionID)
}

// MARK: - Parsing

private func parseComposerSession(_ params: [String: JSONValue]) throws -> UUID {
    guard let raw = params["session_id"]?.stringValue, let id = UUID(uuidString: raw) else {
        throw RPCError.invalidParams("session_id required")
    }
    return id
}

private func parseQueueEntryID(_ raw: JSONValue?, required: Bool) throws -> UUID? {
    guard let raw, raw != .null else {
        if required { throw RPCError.invalidParams("id required: a queued message's id (crow queue list)") }
        return nil
    }
    guard let s = raw.stringValue, let id = UUID(uuidString: s) else {
        throw RPCError.invalidParams("id must be a queued message's id (crow queue list)")
    }
    return id
}

@MainActor
private func sdkSessionForComposer(_ id: UUID, appState: AppState, verb: String) throws -> Session {
    guard let session = appState.sessions.first(where: { $0.id == id }) else {
        throw RPCError.applicationError("Session not found")
    }
    guard session.agentRuntime == .sdk else {
        throw RPCError.applicationError(
            "Session \(session.name) runs its agent in a terminal: \(verb) belong to SDK sessions.")
    }
    return session
}

/// `attachments` on `send`: file names in the session's artifact folder.
func parseAgentAttachmentNames(_ raw: JSONValue?) throws -> [String] {
    guard let raw, raw != .null else { return [] }
    guard let items = raw.arrayValue else {
        throw RPCError.invalidParams("attachments must be an array of uploaded file names")
    }
    return try items.map { item in
        guard let name = item.stringValue, !name.isEmpty else {
            throw RPCError.invalidParams("attachments must be an array of uploaded file names")
        }
        return name
    }
}

/// `command_id` on `send`: the caller's id for the message, a UUID.
func parseAgentCommandID(_ raw: JSONValue?) throws -> UUID? {
    guard let raw, raw != .null else { return nil }
    guard let s = raw.stringValue, let id = UUID(uuidString: s) else {
        throw RPCError.invalidParams("command_id must be a UUID")
    }
    return id
}

/// `model`, `effort` and `permission_mode` on `set-agent-options`, the mode
/// and effort checked against `agent`'s (crow#1872).
func parseAgentOptionsChange(
    _ params: [String: JSONValue], agent: AgentKind = .claudeCode, withoutAsking: Bool = false
) throws -> AgentRuntimeOptionsChange {
    func field(_ key: String) throws -> String? {
        guard let raw = params[key], raw != .null else { return nil }
        guard let s = raw.stringValue?.trimmingCharacters(in: .whitespaces), !s.isEmpty else {
            throw RPCError.invalidParams("\(key) must be a non-empty string")
        }
        return s
    }
    // `default` puts the model or effort back to Claude Code's default: an
    // empty value from here on.
    func choice(_ key: String) throws -> String? {
        guard let s = try field(key) else { return nil }
        return s.lowercased() == AgentComposerOptions.defaultChoice ? "" : s
    }
    func flag(_ key: String) throws -> Bool? {
        guard let raw = params[key], raw != .null else { return nil }
        guard let on = raw.boolValue else { throw RPCError.invalidParams("\(key) must be true or false") }
        return on
    }
    let change = AgentRuntimeOptionsChange(
        permissionMode: try field("permission_mode"), model: try choice("model"), effort: try choice("effort"),
        ultracode: try flag("ultracode"))
    if change.isEmpty {
        throw RPCError.invalidParams("Give at least one of model, effort, permission_mode or ultracode.")
    }
    let modes = AgentComposerOptions.pickerModes(for: agent, withoutAsking: withoutAsking)
    if let mode = change.permissionMode, !modes.contains(mode) {
        throw RPCError.invalidParams(
            "Unknown permission_mode \(mode). "
                + AgentRuntimePermissionMode.unknownMode(modes, asked: mode, agent: agent))
    }
    let efforts = AgentComposerOptions.effortLevels(for: agent)
    if let effort = change.effort, !effort.isEmpty,
       let why = AgentComposerOptions.effortProblem(effort, agent: agent) {
        throw RPCError.invalidParams(
            efforts.isEmpty ? why : "effort must be one of: \(efforts.joined(separator: ", ")), or default.")
    }
    return change
}

// MARK: - Queue and options

/// `send` with mode `queue` on an SDK session: into crowd's queue.
func enqueueAgentMessage(
    queue: AgentMessageQueue, sessionID: UUID, text: String, attachments: [String], id: UUID,
    origin: AgentInputOrigin = .operatorSend
) async throws -> [String: JSONValue] {
    let entry: AgentQueuedMessage
    do {
        entry = try await queue.enqueue(
            sessionID: sessionID, text: text, attachments: attachments, id: id, origin: origin)
    } catch let error as AgentInputError {
        throw RPCError.applicationError(error.localizedDescription)
    }
    return await MainActor.run {
        let entries = queue.state(sessionID).entries
        let position = entries.firstIndex { $0.id == entry.id }
        return [
            "sent": .bool(true),
            "route": .string("sdk"),
            "mode": .string("queue"),
            // Still waiting; false when it went at once (nothing was running).
            "queued": .bool(position != nil),
            "queue_id": .string(entry.id.uuidString.lowercased()),
            "position": position.map { .int($0 + 1) } ?? .null,
            "queue_length": .int(entries.count),
            "command_id": .string(entry.commandID.uuidString.lowercased()),
        ]
    }
}

@MainActor
private func persistAgentOptions(
    _ id: UUID, _ change: AgentRuntimeOptionsChange, appState: AppState, store: JSONStore
) {
    guard let idx = appState.sessions.firstIndex(where: { $0.id == id }) else { return }
    if change.model != nil || change.effort != nil {
        appState.sessions[idx].chooseAgentOptions(model: change.model, effort: change.effort)
    }
    if let mode = change.permissionMode { appState.sessions[idx].agentPermissionMode = mode }
    let updated = appState.sessions[idx]
    store.mutate { data in
        guard let i = data.sessions.firstIndex(where: { $0.id == id }) else { return }
        data.sessions[i].agentModel = updated.agentModel
        data.sessions[i].agentEffort = updated.agentEffort
        data.sessions[i].agentOptionsAgentKind = updated.agentOptionsAgentKind
        data.sessions[i].agentPermissionMode = updated.agentPermissionMode
    }
}

/// What `get-agent-options` answers: the session's model, effort and mode,
/// what the pickers offer, and the context window for the meter.
func agentOptionsJSON(
    session: Session, info: AgentRunnerInfo, catalog: AgentRuntimeCatalog?, source: String, coderAuto: Bool,
    managerAuto: Bool = true, withoutAsking: Bool = false
) -> [String: JSONValue] {
    // What was chosen for this session's agent (crow#1872), else what its
    // runner says is in effect.
    let model = session.currentAgentModel ?? catalog?.model
    // A default the runner can't name now (a change back to it waits for the
    // turn to end) still offers what the list's own `default` row does.
    let chosen = catalog?.model(model ?? AgentComposerOptions.defaultChoice)
    // What it runs in: `default` for an OpenCode session asked for `auto`
    // without the operator's choice behind it (crow#2039).
    let mode = AgentRuntimePermissionMode.effective(
        session.agentPermissionMode
            ?? AgentRuntimePermissionMode.initial(
                for: session.kind, coderViewAutoPermissionMode: coderAuto, managerAutoPermissionMode: managerAuto,
                withoutAsking: withoutAsking),
        for: session.agentKind, withoutAsking: withoutAsking)
    // A Codex session with no model list yet: its harness's levels (crow#1872).
    let effortLevels = chosen?.supportedEffortLevels
        ?? (session.agentKind == .codex ? AgentComposerOptions.effortLevels(for: .codex) : [])
    // The default effort in effect, only as a level this model takes: one
    // read before the model changed was another's.
    let effort = session.currentAgentEffort ?? catalog?.effort.flatMap { effortLevels.contains($0) ? $0 : nil }
    // Claude Code's Auto shows only for a model that has it (unknown: not
    // offered); Codex's, whatever the model, as set-agent-options takes it.
    let autoPerModel = AgentComposerOptions.autoModePerModel(for: session.agentKind)
    let modes = AgentComposerOptions.pickerModes(for: session.agentKind, withoutAsking: withoutAsking).filter {
        $0 != "auto" || !autoPerModel || chosen?.supportsAutoMode == true || mode == "auto"
    }
    let window = ChatContextWindow.maxTokens(model: info.model ?? chosen?.resolvedModel ?? model)
    return [
        "session_id": .string(session.id.uuidString),
        "model": model.map { .string($0) } ?? .null,
        "model_display_name": chosen.map { .string($0.displayName) } ?? .null,
        "effort": effort.map { .string($0) } ?? .null,
        // None chosen: `model` and `effort` are the defaults, null when not known.
        "model_default": .bool(session.currentAgentModel == nil),
        "effort_default": .bool(session.currentAgentEffort == nil),
        "effort_levels": .array(effortLevels.map { .string($0) }),
        "permission_mode": .string(mode),
        "permission_mode_label": .string(AgentComposerOptions.label(forMode: mode)),
        // False: Auto stays offered when the model changes (the web picker).
        "auto_per_model": .bool(autoPerModel),
        "permission_modes": .array(modes.map { value in
            .object([
                "value": .string(value),
                "label": .string(AgentComposerOptions.label(forMode: value)),
                "description": .string(AgentComposerOptions.description(forMode: value, agent: session.agentKind)),
            ])
        }),
        "models": .array((catalog?.models ?? []).map(\.json)),
        "catalog": .string(source),
        // Null: not offered. It is the running agent's, never a kept choice.
        "ultracode": (info.acceptsLiveOptions && source == "live" ? catalog?.ultracode : nil).map { .bool($0) } ?? .null,
        "context_window": window.map { .int($0) } ?? .null,
    ]
}
