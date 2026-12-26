import CrowCore
import CrowEngine
import CrowIPC
import CrowPersistence
import Foundation

/// `start-work` (crow#1803, part of #1802): a deterministic
/// `/crow-workspace <url>` for one ticket URL, run in `crowd` with no LLM.
/// ``StartWorkRunner`` does the work; this validates the params and loads
/// the config.
///
/// The answer is `setup.sh`'s JSON whether setup worked or not: `status:
/// "ok"` with `session_id`, `terminal_id`, `runtime`, `worktree_path` and
/// `branch`, or `status: "error"` with `step`, `message` and `partial`. Only a
/// malformed request is an RPC error. While `deterministicDispatch.enabled` is
/// on, the board, Scratch, MCP and label-watcher entry points run the same
/// steps through ``makeLiveDispatcher(appState:devRoot:eventHub:sessionService:io:log:)`` (crow#1804).
///
/// Lane: on `url` (`RPCLanePolicy`), so a double-click can't race two
/// sessions onto one ticket; the second finds the worktree and is refused.
func makeStartWorkHandlers(devRoot: String, io: StartWorkIO? = nil) -> [String: CommandRouter.Handler] {
    let handlers: [String: CommandRouter.Handler] = [
        "start-work": { params in
            try await mapRPCError {
                let request = try startWorkRequest(params)
                guard let config = ConfigStore.loadConfig(devRoot: devRoot) else {
                    throw RPCError.applicationError("No Crow config under \(devRoot)/.claude/config.json")
                }
                let result = await runStartWork(request, config: config, devRoot: devRoot, io: io)
                let status = result["status"]?.stringValue ?? "?"
                let detail = status == "ok"
                    ? (result["session_id"]?.stringValue ?? "")
                        + (StartWorkRunner.warningText(result).map { " warning: \($0)" } ?? "")
                    : "\(result["step"]?.stringValue ?? ""): \(result["message"]?.stringValue?.prefix(200) ?? "")"
                CrowLog.automation("start-work \(request.url): \(status) \(detail)\(StartWorkRunner.clonedText(result))")
                return result
            }
        },
    ]
    return handlers
}

/// One `start-work` run against `config`, on the live IO unless a test
/// passes its own. Shared by the RPC and deterministic dispatch (crow#1804).
func runStartWork(
    _ request: StartWorkRequest, config: AppConfig, devRoot: String, io: StartWorkIO? = nil
) async -> [String: JSONValue] {
    let liveIO = io ?? StartWorkIO.live(jiraAuthorization: {
        config.jiraCredential.flatMap { JiraCredentialResolver.resolve($0) }
    })
    return await StartWorkRunner(devRoot: devRoot, config: config, io: liveIO).run(request)
}

/// The dispatcher deterministic dispatch runs through (crow#1804): live
/// `start-work` with the config read fresh on each run, session names from
/// `appState`, and outcomes pushed as Auto-Workspace Created notifications,
/// and every finished dispatch recorded in `log` (crow#1805).
/// One per crowd, shared by the board, Scratch, MCP and label-watcher entry
/// points so its concurrency cap covers them all.
///
/// A failure's fallback Manager (crow#1806) is an extra Manager made through
/// `createManagerSession`, the `create-manager --prompt-file` path: tagged
/// with the ticket's workspace, its brief passed on first launch, never
/// pasted. Without a `sessionService` (no tmux) none is made, and the failure
/// stays on the board row and in the notification. Never the primary.
func makeLiveDispatcher(
    appState: AppState, devRoot: String, eventHub: EventHub, sessionService: SessionService? = nil,
    io: StartWorkIO? = nil, log: DispatchLog? = nil
) -> DeterministicDispatcher {
    DeterministicDispatcher(io: .init(
        run: { request in
            guard let config = ConfigStore.loadConfig(devRoot: devRoot) else {
                return [
                    "status": .string("error"), "step": .string("load_config"),
                    "message": .string("No Crow config under \(devRoot)/.claude/config.json"),
                    "partial": .object([:]), "retries": .array([]),
                ]
            }
            return await runStartWork(request, config: config, devRoot: devRoot, io: io)
        },
        sessionName: { id in
            await MainActor.run { appState.sessions.first { $0.id == id }?.name }
        },
        notify: { key, title, body in
            await eventHub.broadcastNotification(
                event: .autoWorkspaceCreated, key: key, title: title, body: body)
        },
        config: { ConfigStore.loadConfig(devRoot: devRoot) },
        createManager: { base, prompt, workspaceID in
            guard let sessionService else { return nil }
            // Where the Manager default decides it, wait for crowd's first
            // host check first (crow#1875); the name is picked after, so it
            // can't collide with a Manager made meanwhile.
            let host = await sessionService.sdkHostForNewManager(
                agentKind: await MainActor.run { appState.agentKind(for: .manager) })
            return await MainActor.run {
                let name = DispatchFallback.uniqueName(base, existing: Set(appState.sessions.map(\.name)))
                let id = sessionService.createManagerSession(
                    name: name, cwd: devRoot, initialPrompt: prompt, workspaceID: workspaceID, sdkHost: host)
                return DispatchFallbackManager(id: id, name: name)
            }
        },
        record: { outcome in
            // crow#1805: the locked primary Manager's view lists it.
            guard let log else { return }
            do {
                try log.record(DispatchLogEntry(outcome: outcome))
            } catch {
                CrowLog.automation("dispatch log: couldn't write \(log.fileURL.path): \(error.localizedDescription)")
            }
        }))
}

/// Whether URL dispatches go through `start-work` (crow#1804), read fresh
/// from config.json on each call like every other automation flag.
func deterministicDispatchEnabled(devRoot: String) -> Bool {
    ConfigStore.loadConfig(devRoot: devRoot)?.deterministicDispatch.enabled == true
}

/// The dispatcher, or the error that says why a flag-on dispatch can't run.
/// A crowd that turned the flag on always has one; the error is for a router
/// built without it (tests), so it never falls back to typing into the primary.
func requireDispatcher(_ dispatcher: DeterministicDispatcher?) throws -> DeterministicDispatcher {
    guard let dispatcher else {
        throw DaemonRPCError.applicationError(
            "Deterministic dispatch is on (crow automation set --deterministic-dispatch), "
            + "but this crowd has no dispatcher")
    }
    return dispatcher
}

/// The `start-work` params: `url` (required), `explore`, `unattended`
/// (booleans, default false) and `runtime` (`terminal` or `sdk`).
func startWorkRequest(_ params: [String: JSONValue]) throws -> StartWorkRequest {
    guard let url = params["url"]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines), !url.isEmpty else {
        throw RPCError.invalidParams("url required")
    }
    func flag(_ name: String) throws -> Bool {
        switch params[name] {
        case nil, .null?: return false
        case .bool(let value)?: return value
        default: throw RPCError.invalidParams("\(name) must be true or false")
        }
    }
    var runtime: String?
    if let raw = params["runtime"], raw != .null {
        guard let value = raw.stringValue, ["terminal", "sdk"].contains(value) else {
            throw RPCError.invalidParams("runtime must be one of: terminal, sdk")
        }
        runtime = value
    }
    // `crow start-work` run inside a Crow session (crow#1820). Passed to
    // setup.sh, whose `crow new-session` sends it on; crowd decides there
    // whether it becomes the parent. Anything but a UUID reads as none.
    let caller = SessionLineage.callerID(params["from_session"]?.stringValue)
    return StartWorkRequest(
        url: url, explore: try flag("explore"), unattended: try flag("unattended"), runtime: runtime,
        callerSessionID: caller)
}
