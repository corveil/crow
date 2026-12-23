import CrowCore
import CrowEngine
import CrowIPC
import CrowPersistence
import Foundation

/// Scratch list (CROW-1231). Mutations go through the injected `JSONStore`
/// via `TodoRepository` — never a throwaway store.
func makeTodoHandlers(
    appState: AppState,
    store: JSONStore,
    sessionService: SessionService?,
    devRoot: String,
    dispatcher: DeterministicDispatcher? = nil
) -> [String: CommandRouter.Handler] {
    let repo = TodoRepository(store: store)
    let handlers: [String: CommandRouter.Handler] = [
        "todo-list": { params in
            try await mapRPCError {
                let items = try TodoRPC.filtered(repo.all(), params: params)
                return ["todos": .array(items.map { TodoRPC.todoJSON($0) })]
            }
        },
        "todo-get": { params in
            try await mapRPCError {
                let item = try requireTodo(id: try TodoRPC.decodeID(params), repo: repo)
                return ["todo": TodoRPC.todoJSON(item)]
            }
        },
        "todo-add": { params in
            try await mapRPCError {
                // Agent + workspace (CROW-1387): explicit param → the creating
                // Manager's tag and agent → the defaults. Errors only when no
                // workspace resolves.
                let creatorID = params["from_session"]?.stringValue.flatMap(UUID.init)
                let creator = await MainActor.run {
                    creatorID.flatMap { id in appState.sessions.first(where: { $0.id == id }) }
                }
                let target = try TodoRPC.captureTarget(
                    params: params, creator: creator,
                    config: ConfigStore.loadConfig(devRoot: devRoot) ?? AppConfig())
                let item = TodoItem(
                    text: try TodoRPC.decodeText(params["text"]),
                    note: TodoRPC.decodeNote(params["note"]),
                    tags: try TodoRPC.decodeTags(params["tags"]),
                    priority: try TodoRPC.decodePriority(params["priority"]),
                    workspace: target.workspace,
                    agentKind: target.agentKind
                )
                repo.save(item)
                return ["todo": TodoRPC.todoJSON(item)]
            }
        },
        "todo-edit": { params in
            try await mapRPCError {
                var item = try requireTodo(id: try TodoRPC.decodeID(params), repo: repo)
                item = try TodoRPC.applyingEdit(
                    item, params: params, config: todoConfig(params, devRoot: devRoot))
                repo.save(item)
                return ["todo": TodoRPC.todoJSON(item)]
            }
        },
        "todo-delete": { params in
            try await mapRPCError {
                let id = try TodoRPC.decodeID(params)
                _ = try requireTodo(id: id, repo: repo)
                _ = repo.delete(id: id)
                return ["deleted": .bool(true), "todo_id": .string(id.uuidString)]
            }
        },
        "todo-done": { params in
            try await mapRPCError { try setTodoState(.done, params: params, repo: repo) }
        },
        "todo-reopen": { params in
            try await mapRPCError { try setTodoState(.captured, params: params, repo: repo) }
        },
        "todo-park": { params in
            try await mapRPCError { try setTodoState(.parked, params: params, repo: repo) }
        },
        "todo-drop": { params in
            try await mapRPCError { try setTodoState(.dropped, params: params, repo: repo) }
        },
        "todo-link": { params in
            try await mapRPCError {
                let item = try requireTodo(id: try TodoRPC.decodeID(params), repo: repo)
                let type = try TodoRPC.decodeLinkType(params["type"])
                let url = params["url"]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines)
                let nonemptyURL = (url?.isEmpty == false) ? url : nil
                let sessionID = params["session_id"]?.stringValue.flatMap(UUID.init)
                    ?? nonemptyURL.flatMap(UUID.init)
                let label = params["label"]?.stringValue?
                    .trimmingCharacters(in: .whitespacesAndNewlines)
                let link: TodoLink
                switch type {
                case .session:
                    guard let sessionID else {
                        throw RPCError.invalidParams(
                            "session links need --session (a session UUID) or --url set to a session UUID")
                    }
                    // crow#1805: a link is how Explore, Ticket and talk find
                    // the Manager they type into.
                    try PrimaryManagerLock.refuse(
                        "Linking a Scratch item to the primary Manager", sessionID: sessionID, devRoot: devRoot)
                    link = TodoLink(
                        type: .session,
                        url: nonemptyURL,
                        sessionID: sessionID,
                        label: (label?.isEmpty == false) ? label! : "session")
                case .ticket, .pr, .custom:
                    guard let nonemptyURL else {
                        throw RPCError.invalidParams("url is required for type \(type.rawValue)")
                    }
                    if type != .custom, !isSafeIssueURL(nonemptyURL) {
                        throw RPCError.invalidParams(
                            "url must be a well-formed http(s) URL with no control characters")
                    }
                    link = TodoLink(
                        type: type,
                        url: nonemptyURL,
                        label: (label?.isEmpty == false) ? label! : type.rawValue)
                }
                // The filing Manager attaches each issue it filed. A URL that
                // is already linked is a no-op, and only the first ticket link
                // moves the item to `ticketed` (CROW-1416).
                let next = TodoRPC.linking(link, to: item)
                if next != item { repo.save(next) }
                return ["todo": TodoRPC.todoJSON(next)]
            }
        },
        "todo-explore": { params in
            try await mapRPCError {
                try await openScratchManager(
                    .explore, params: params, repo: repo, appState: appState,
                    sessionService: sessionService, devRoot: devRoot)
            }
        },
        "todo-ticket": { params in
            try await mapRPCError {
                try await openScratchManager(
                    .ticket, params: params, repo: repo, appState: appState,
                    sessionService: sessionService, devRoot: devRoot)
            }
        },
        "todo-work": { params in
            try await mapRPCError {
                try await workTodo(
                    params: params, repo: repo, appState: appState,
                    sessionService: sessionService, devRoot: devRoot, dispatcher: dispatcher)
            }
        },
        "todo-talk": { params in
            try await mapRPCError {
                try await talkTodo(
                    params: params, repo: repo, appState: appState, sessionService: sessionService, devRoot: devRoot)
            }
        },
    ]
    return handlers
}

/// The config a `todo-edit` `workspace` param resolves against. Only read from
/// disk when the param is present, so an edit without `--workspace` never
/// touches it.
private func todoConfig(_ params: [String: JSONValue], devRoot: String) -> AppConfig {
    guard params["workspace"] != nil else { return AppConfig() }
    return ConfigStore.loadConfig(devRoot: devRoot) ?? AppConfig()
}

private func requireTodo(id: UUID, repo: TodoRepository) throws -> TodoItem {
    guard let item = repo.find(id: id) else {
        throw RPCError.applicationError("Todo not found")
    }
    return item
}

private func setTodoState(
    _ state: TodoState, params: [String: JSONValue], repo: TodoRepository
) throws -> [String: JSONValue] {
    let item = TodoRPC.applyingState(
        state, to: try requireTodo(id: try TodoRPC.decodeID(params), repo: repo))
    repo.save(item)
    return ["todo": TodoRPC.todoJSON(item)]
}

/// Explore and Ticket share one Manager open, `ScratchManagerOpen` in
/// CrowEngine. This passes it the daemon's spawn and tmux paths.
///
/// MCP `explore_todo` / `ticket_todo` (#1496, ADR 0019 CROW-1561 decision
/// 4(b)) are `sessions:spawn` tools: rate limited, audited, the item's text
/// marked in the brief, and on the live-Manager path the opt-out and
/// agent-pane checks before the pointer is typed. See
/// `EngineMCPGuard.dispatchTodo`.
private func openScratchManager(
    _ mode: ScratchManagerOpen.Mode,
    params: [String: JSONValue],
    repo: TodoRepository,
    appState: AppState,
    sessionService: SessionService?,
    devRoot: String
) async throws -> [String: JSONValue] {
    // The session that asked (crow#1820): the stdio caller's over MCP,
    // `from_session` from `crow todo explore|ticket`. A Manager this opens
    // records it as its parent; re-pointing a live Manager changes nothing.
    let caller = EngineMCPGuard.lineageCaller(origin: try daemonMCPOrigin(params), params: params)
    // Read here, off the main actor; the effect below runs on it.
    let lineageConfig = caller == nil ? AppConfig() : (ConfigStore.loadConfig(devRoot: devRoot) ?? AppConfig())
    let effects = sessionService.map { service in
        ScratchManagerOpen.Effects(
            createManager: { name, agentKind, brief, workspaceID in
                await service.createManagerSessionOnTheDefaultRuntime(
                    name: name, cwd: devRoot, agentKind: agentKind,
                    initialPrompt: brief, workspaceID: workspaceID,
                    parentSessionID: SessionLineage.parent(
                        of: caller, sessions: appState.sessions, config: lineageConfig))
            },
            managerTerminal: { id in await managerTerminal(sessionID: id, appState: appState) },
            sendLine: { id, line in
                (try? await sendToManager(sessionID: id, text: line, appState: appState, sessionService: service)) ?? false
            },
            runtimeSeeded: { id in await service.sdkManagerSeeded(sessionID: id) })
    }
    let config: @Sendable () -> AppConfig = { ConfigStore.loadConfig(devRoot: devRoot) ?? AppConfig() }
    if let origin = try daemonMCPOrigin(params) {
        // A live Manager on the SDK runtime is written to through its input
        // route (crow#1634).
        let runtime = await sessionService?.agentRuntime
        let router = await MainActor.run { runtime.map { AgentInputRouter(appState: appState, runtime: $0) } }
        return try await EngineMCPGuard.dispatchTodo(
            origin: origin, mode: mode, params: params, repo: repo, appState: appState,
            devRoot: devRoot, config: config, limiter: .shared, effects: effects,
            mcp: ScratchManagerOpen.MCP(caller: origin.caller, router: router))
    }
    return try await ScratchManagerOpen.open(
        mode: mode, params: params, repo: repo, appState: appState, devRoot: devRoot,
        config: config, effects: effects)
}

/// Poll for the Manager's first terminal; nil if it never appears.
private func managerTerminal(sessionID: UUID, appState: AppState) async -> SessionTerminal? {
    for _ in 0..<TodoRPC.managerTerminalPolls {
        if let terminal = await MainActor.run(body: { appState.terminals[sessionID]?.first }) {
            return terminal
        }
        try? await Task.sleep(nanoseconds: TodoRPC.managerTerminalPollNanos)
    }
    return nil
}

/// Deliver one short line (the brief pointer, or `todo talk` text) to an
/// existing Manager. Waits briefly for the agent to own the pane, types the
/// line, and retries a bare Enter once if the agent stayed idle ("words in
/// the box"). Never re-sends the text: a second copy is how a Scratch brief
/// landed offset and truncated (CROW-1327). Scratch briefs themselves are
/// never routed through here — fresh Managers take them as argv, live ones
/// get ``TodoRPC/briefPointer(path:)``.
///
/// A Manager on the SDK runtime gets the line as one queued turn with a
/// command id through its input route instead (crow#1634): no pane to wait
/// for, no Enter to retry. Throws when the route refuses it.
private func sendToManager(
    sessionID: UUID,
    text: String,
    appState: AppState,
    sessionService: SessionService?
) async throws -> Bool {
    if let sessionService, await sessionService.isSDKManager(sessionID) {
        do {
            try await sessionService.deliverToSDKManager(sessionID: sessionID, text: text, origin: .scratch)
            return true
        } catch {
            throw RPCError.applicationError(error.localizedDescription)
        }
    }
    guard let terminal = await managerTerminal(sessionID: sessionID, appState: appState) else {
        return false
    }

    func hookEventNames() async -> [String] {
        await MainActor.run {
            appState.hookState(for: sessionID).hookEvents.map(\.eventName)
        }
    }
    func activity() async -> AgentActivityState {
        await MainActor.run {
            appState.hookState(for: sessionID).activityState
        }
    }
    func paneCommand() async -> String? {
        await MainActor.run { TerminalRouter.paneCurrentCommand(terminal) }
    }

    var announced = TodoRPC.agentHasAnnounced(hookEventNames: await hookEventNames())
    var agentInPane = TodoRPC.paneLooksLikeAgent(await paneCommand() ?? "")
    let alreadyAnnounced = announced
    if !announced && !agentInPane {
        for _ in 0..<TodoRPC.existingAgentAnnouncePolls {
            announced = TodoRPC.agentHasAnnounced(hookEventNames: await hookEventNames())
            agentInPane = TodoRPC.paneLooksLikeAgent(await paneCommand() ?? "")
            if announced || agentInPane { break }
            try? await Task.sleep(nanoseconds: TodoRPC.agentAnnouncePollNanos)
        }
    }
    let composerReady = announced || agentInPane
    try? await Task.sleep(nanoseconds: alreadyAnnounced
        ? TodoRPC.alreadyUpSettleNanos
        : TodoRPC.composerSettleNanos)

    var payload = text
    if !payload.hasSuffix("\n") { payload += "\n" }
    await MainActor.run {
        TerminalRouter.send(terminal, text: payload)
    }

    try? await Task.sleep(nanoseconds: TodoRPC.submitConfirmNanos)
    if TodoRPC.shouldRetryEnter(
        activity: await activity(),
        agentAnnounced: composerReady,
        promptAccepted: false
    ) {
        await MainActor.run {
            TerminalRouter.send(terminal, text: "\n")
        }
    }
    return true
}

private func workTodo(
    params: [String: JSONValue],
    repo: TodoRepository,
    appState: AppState,
    sessionService: SessionService?,
    devRoot: String,
    dispatcher: DeterministicDispatcher?
) async throws -> [String: JSONValue] {
    var item = try requireTodo(id: try TodoRPC.decodeID(params), repo: repo)
    guard let url = item.linkedTicketURL else {
        throw RPCError.applicationError(
            "Link a ticket first (`crow todo link --type ticket`)")
    }
    guard sessionService != nil else {
        throw RPCError.applicationError("Working a todo requires tmux on the daemon host")
    }
    guard isSafeIssueURL(url) else {
        throw RPCError.invalidParams("linked ticket url is not a well-formed http(s) URL")
    }
    var result: [String: JSONValue] = ["ok": .bool(true)]
    if deterministicDispatchEnabled(devRoot: devRoot) {
        // crow#1804: `start-work` sets the session up; nothing reaches the primary.
        let label = item.text.split(separator: "\n").first.map { String($0.prefix(120)) }
        let ack = try await requireDispatcher(dispatcher).start(
            [DispatchRequest(url: url, origin: .scratch, label: label)]).first ?? .dispatched
        result["route"] = .string("start-work")
        result["status"] = .string(ack.rawValue)
    } else {
        _ = try await sendToPrimaryManager(
            workspaceLaunchCommand(urls: [url], explore: false), appState: appState,
            sessionService: sessionService, origin: .scratch)
    }
    item.state = .working
    item.updatedAt = Date()
    repo.save(item)
    result["todo"] = TodoRPC.todoJSON(item)
    return result
}

private func talkTodo(
    params: [String: JSONValue],
    repo: TodoRepository,
    appState: AppState,
    sessionService: SessionService?,
    devRoot: String
) async throws -> [String: JSONValue] {
    let item = try requireTodo(id: try TodoRPC.decodeID(params), repo: repo)
    guard let sessionID = item.linkedSessionID else {
        throw RPCError.applicationError("Explore this item first (`crow todo explore`)")
    }
    // crow#1805: nothing types into the primary while deterministic dispatch
    // locks it.
    try PrimaryManagerLock.refuse("crow todo talk to the primary Manager", sessionID: sessionID, devRoot: devRoot)
    guard let text = params["text"]?.stringValue, !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
        throw RPCError.invalidParams("text is required")
    }
    let sent = try await sendToManager(
        sessionID: sessionID, text: text, appState: appState, sessionService: sessionService)
    guard sent else {
        throw RPCError.applicationError("The linked Manager has no terminal")
    }
    return ["todo": TodoRPC.todoJSON(item), "sent": .bool(true), "session_id": .string(sessionID.uuidString)]
}
