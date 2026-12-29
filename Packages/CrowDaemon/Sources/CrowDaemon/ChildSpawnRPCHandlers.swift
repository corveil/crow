import CrowCore
import CrowEngine
import CrowIPC
import CrowPersistence
import Foundation

/// `spawn-child` (crow#1823): start a ticketless child session that owns one
/// PR. `crow spawn-child` and MCP `spawn_child` call it.
///
/// Params: `parent_session_id` (optional: without it, a top-level ticketless
/// session, crow#1834), `workspace` (default: the parent's), exactly one of
/// `task` (with `repo`) or `pr_url`, and optional `name`, `base_branch`,
/// `agent_kind` (`claude-code`, the default, or `codex`), `model`, `effort`
/// and `permission_mode` (crow#1988; ``AgentStartChoice``, local callers only).
/// ``ChildSpawnRunner`` checks every refusal before anything is created,
/// makes the worktree (or takes over the parent's), creates the session, and
/// writes what `/crow-workspace` writes into a worktree. This handler then
/// starts its agent on the SDK runtime with the first message.
///
/// The answer carries `session_id`, `name`, `worktree_path`, `branch`,
/// `workspace`, `repo`, `parent_session_id`, `agent_kind`, `permission_mode`,
/// `took_over_worktree`, `prompt_path` (null when the file couldn't be
/// written), `agent_started` and, with `pr_url`, `pr_url`, `pr_number` and
/// `pr_link_id`. A refusal is an RPC error whose message says why, and means
/// nothing was created. A session whose agent didn't start is still
/// returned, with `agent_started: false` and a `warning` that says how to
/// start it. A takeover's `warning` tells the parent to stop working in the
/// worktree it handed over.
///
/// `notify_takeover: true` (crow#1833) is for a caller that isn't the
/// parent's own agent, as the Inbox's **Spawn a child** isn't: the parent's
/// agent never reads this answer, so on a takeover crowd tells it itself
/// (``tellParentOfTakeover(_:notify:)``) and adds `parent_notice`. It is
/// not `notify` (`false` turns the child's notices off, crow#1831), nor
/// the answer's `notify_parent` (whether those notices are on).
///
/// `attachments` (``StartAttachments``) are files uploaded before the session
/// existed, as New's are: checked before anything is created, copied into the
/// new session's artifact folder, and sent with its first message. Local
/// callers only; the MCP path refuses them.
///
/// `host` (crow#1941: which machine a session with no parent runs on) is
/// taken by ``makeSpawnChildHostRoute(original:picker:repoSlug:)``, wired
/// over this handler; it calls this one, without `host`, for this machine.
///
/// Lane: on `parent_session_id` (`RPCLanePolicy`), so two spawns from one
/// parent can't both pass its cap.
func makeChildSpawnHandlers(
    appState: AppState,
    store: JSONStore,
    devRoot: String,
    agentRuntime: (any AgentRuntimeControl)?,
    sessionService: SessionService?,
    io: ChildSpawnIO? = nil,
    launches: AgentLaunchLedger = .shared,
    notifyAgent: AgentNotifier? = nil,
    sdkHost: @escaping @Sendable () async -> AgentRuntimeStatus? = { nil }
) -> [String: CommandRouter.Handler] {
    let handlers: [String: CommandRouter.Handler] = [
        "spawn-child": { params in
            try await mapRPCError {
                guard let config = ConfigStore.loadConfig(devRoot: devRoot) else {
                    throw RPCError.applicationError("No Crow config under \(devRoot)/.claude/config.json")
                }
                let origin = try daemonMCPOrigin(params)
                let attached = try startAttachments(params, origin: origin)
                let spawn: @Sendable (ChildSpawnRequest) async throws -> [String: JSONValue] = { request in
                    try await runSpawnChild(
                        request, attached: attached, config: config, devRoot: devRoot, appState: appState, store: store,
                        agentRuntime: agentRuntime, sessionService: sessionService, io: io, launches: launches,
                        sdkHost: sdkHost)
                }
                @Sendable func tellingTheParent(_ result: [String: JSONValue]) async -> [String: JSONValue] {
                    await MainActor.run {
                        var told = result
                        tellParentOfTakeover(&told, notify: notifyAgent)
                        return told
                    }
                }
                if let origin {
                    let result = try await EngineMCPGuard.spawnChild(
                        origin: origin, params: params, config: config, appState: appState, limiter: .shared,
                        spawn: spawn)
                    // crow#1833: an MCP caller that named another session as
                    // the parent (a token or OAuth client is no session at
                    // all): that session's agent never reads this answer, so
                    // crowd tells it about a takeover, as for the CLI.
                    let parent = result["parent_session_id"]?.stringValue.flatMap(UUID.init(uuidString:))
                    guard let parent, parent != origin.caller.sessionID else { return result }
                    return await tellingTheParent(result)
                }
                let request: ChildSpawnRequest
                do {
                    request = try ChildSpawn.request(from: params)
                } catch let refusal as ChildSpawnRefusal {
                    throw RPCError.invalidParams(refusal.message)
                }
                let result = try await spawn(request)
                guard params["notify_takeover"]?.boolValue == true else { return result }
                return await tellingTheParent(result)
            }
        },
    ]
    return handlers
}

/// One spawn: the runner, then the agent. A refusal becomes an application
/// error carrying its message. `attached` are the uploaded files its first
/// message takes.
func runSpawnChild(
    _ request: ChildSpawnRequest, attached: [AgentRuntimeAttachment] = [], config: AppConfig, devRoot: String, appState: AppState, store: JSONStore,
    agentRuntime: (any AgentRuntimeControl)?, sessionService: SessionService?, io: ChildSpawnIO?,
    launches: AgentLaunchLedger, sdkHost: @escaping @Sendable () async -> AgentRuntimeStatus? = { nil }
) async throws -> [String: JSONValue] {
    let runner = ChildSpawnRunner(devRoot: devRoot, config: config, io: io ?? .live(), sdkHost: sdkHost)
    let spawned: (result: [String: JSONValue], sessionID: UUID, prompt: String)
    do {
        spawned = try await runner.run(request, appState: appState, store: store)
    } catch let refusal as ChildSpawnRefusal {
        CrowLog.automation("spawn-child: refused (\(refusal.code)): \(refusal.message.prefix(300))")
        // Thrown as it is: `mapRPCError` makes it the RPC's application error.
        throw refusal
    }
    var result = spawned.result
    let id = spawned.sessionID.uuidString
    // crow#1833: the child holds the PR now, so any session's offer of it
    // goes at once (the next poll would drop it too).
    if case .pr(let url) = request.work, let key = SecondPROffers.key(result["pr_url"]?.stringValue ?? url) {
        await MainActor.run { _ = SecondPROffers.withdraw(key: key, appState: appState) }
    }
    let files = StartAttachments.adopt(attached, into: spawned.sessionID)
    var retry = spawnChildRetryHint(sessionID: id, promptPath: result["prompt_path"]?.stringValue)
    if !files.isEmpty {
        // The prompt file has no word of them.
        retry += ". Then tell it about the attached files: " + files.map(\.path).joined(separator: ", ")
    }
    guard let agentRuntime else {
        result["agent_started"] = .bool(false)
        ChildSpawnRunner.addWarning("The session was created, but this crowd runs no SDK runtime. " + retry, to: &result)
        return result
    }
    do {
        let attention = await MainActor.run { sessionService?.attention }
        _ = try await AgentRuntimeLaunch.start(
            sessionID: spawned.sessionID, prompt: StartAttachments.prompt(spawned.prompt, transcriptsOf: files),
            attachments: files, appState: appState, runtime: agentRuntime,
            ledger: launches, attention: attention)
        result["agent_started"] = .bool(true)
    } catch {
        result["agent_started"] = .bool(false)
        ChildSpawnRunner.addWarning(
            "The session was created, but its agent didn't start: \(error.localizedDescription). " + retry,
            to: &result)
    }
    CrowLog.automation(
        "spawn-child: \(result["name"]?.stringValue ?? id) (\(id)) agent_started=\(result["agent_started"]?.boolValue == true)")
    return result
}

/// The files a start's `attachments` name, checked. An MCP caller can't upload
/// any, so it can't name any.
func startAttachments(
    _ params: [String: JSONValue], origin: MCPWriteOrigin?
) throws -> [AgentRuntimeAttachment] {
    do {
        guard let attachments = try StartAttachments.from(params: params) else { return [] }
        guard origin == nil else { throw StartAttachments.Invalid("attachments aren't accepted over MCP") }
        return try attachments.uploaded()
    } catch let invalid as StartAttachments.Invalid {
        throw RPCError.invalidParams(invalid.message)
    }
}

/// Tells a session's agent a one-line notice, now or once it can take one
/// (``AutoRespondCoordinator/notifyAgent(sessionID:key:text:)``).
typealias AgentNotifier = @MainActor @Sendable (_ sessionID: UUID, _ key: String, _ text: String)
    -> AgentNoticeDelivery

/// The notifier crowd wires: auto-respond's, which knows each session's way
/// in (terminal or SDK runtime) and when it can't take text.
func agentNotifier(_ autoRespond: AutoRespondCoordinator?) -> AgentNotifier? {
    guard let autoRespond else { return nil }
    return { sessionID, key, text in autoRespond.notifyAgent(sessionID: sessionID, key: key, text: text) }
}

/// After a spawn the parent's agent didn't run itself (the Inbox's **Spawn a
/// child**; crow#1833): when the child took over one of the parent's worktrees,
/// tell the parent's agent to stop working there, since the answer's `warning`
/// never reaches it. Sets `parent_notice` on the answer: `sent`; `queued`, an
/// SDK agent that gets it once it can take a message; or `not_sent`, an agent
/// nothing can reach now (not running, a usage-limited terminal agent). No
/// takeover, no notice.
@MainActor
func tellParentOfTakeover(_ result: inout [String: JSONValue], notify: AgentNotifier?) {
    guard result["took_over_worktree"]?.boolValue == true,
          let parentText = result["parent_session_id"]?.stringValue, let parentID = UUID(uuidString: parentText),
          let path = result["worktree_path"]?.stringValue else { return }
    let child = result["session_id"]?.stringValue ?? ""
    let notice = SecondPROffers.takeoverNotice(
        childName: result["name"]?.stringValue ?? "a child session", prURL: result["pr_url"]?.stringValue ?? "",
        worktreePath: path, branch: result["branch"]?.stringValue ?? "")
    let delivery = notify?(parentID, "childTakeover|\(child)", notice) ?? .notSent
    result["parent_notice"] = .string(delivery.rawValue)
    CrowLog.automation(
        "spawn-child: notice to parent session=\(parentText) that \(child) took over \(path): \(delivery.rawValue)")
}

/// How to start a spawned child whose agent didn't start. It names the
/// prompt file only when the file was written; otherwise the caller passes
/// the brief itself.
func spawnChildRetryHint(sessionID: String, promptPath: String?) -> String {
    if let promptPath {
        return "Start it with: crow start-agent --session \(sessionID) --prompt-file \(promptPath)"
    }
    return "Its prompt file couldn't be written, so start it with: "
        + "crow start-agent --session \(sessionID) --prompt \"<the brief>\""
}
