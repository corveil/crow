import CrowCore
import CrowIPC
import CrowPersistence
import Foundation

/// crowd's side of the `sessions:spawn` guards (CROW-1563, ADR 0019 "session
/// writes over MCP", CROW-1561): the MCP modes of `create-manager`,
/// `work-on-issue` and `start-review`.
///
/// The three RPCs live in CrowDaemon. Each one, when its params carry
/// `mcp_origin`, hands its work to a function here, so every guard sits in one
/// testable place and the daemon handler keeps only the spawn itself:
///
/// - the rate limit, 3 calls an hour per grant across the three tools (3c),
///   checked first so every call that reaches crowd counts, refused or not;
/// - one audit line per call, whatever the outcome (3a);
/// - `create-manager`: no `from_session`, a prompt that passes
///   ``MCPSpawnGuard/promptProblem(_:)``, and the `[via MCP: …] ` marker at its
///   start (3b);
/// - `work-on-issue` and `start-review`: the URL re-parsed and rebuilt, and a
///   configured workspace tracking its repository (3g);
/// - `work-on-issue`: the primary Manager's opt-out (3d), and its agent, not a
///   shell, in the pane it types into (3e);
/// - `todo-explore` and `todo-ticket` (#1496, decision 4(b)): the same budget
///   and audit, the item's text marked in the brief, and on the live-Manager
///   path the guards of a write into an existing session.
extension EngineMCPGuard {

    /// Admit one `sessions:spawn` call against the per-grant limit. A spawn has
    /// no target session to count against.
    nonisolated static func admitSpawn(_ origin: MCPWriteOrigin, limiter: MCPRateLimiter) throws {
        if let limited = limiter.admit(caller: origin.caller, scope: .sessionsSpawn, sessionID: nil) {
            throw Refusal(message: limited)
        }
    }

    /// The URL in `params`, re-parsed, rebuilt and checked against the
    /// configured workspaces (3g). The tool layer already sent the canonical
    /// form; crowd checks again because only it can read the workspaces.
    nonisolated static func spawnURL(
        _ params: [String: JSONValue], expecting kind: MCPSpawnURL.Kind, config: AppConfig
    ) throws -> MCPSpawnURL {
        guard let raw = params["url"]?.stringValue, !raw.isEmpty else {
            throw RPCError.invalidParams("url required")
        }
        do {
            return try MCPSpawnURL.tracked(raw, expecting: kind, config: config)
        } catch let error as MCPSpawnURL.Refusal {
            throw Refusal(message: error.message)
        }
    }

    // MARK: - Lineage (crow#1820)

    /// The session a spawn names as its caller, which crowd records as the new
    /// session's parent (`SessionLineage.parent`). In MCP mode it is the stdio
    /// caller's own session, from the transport, and a `from_session` param is
    /// never read: a token or OAuth caller isn't a Crow session and names none.
    /// Otherwise it is the CLI's `from_session`, its `$CROW_SESSION_ID`.
    public nonisolated static func lineageCaller(origin: MCPWriteOrigin?, params: [String: JSONValue]) -> UUID? {
        if let origin { return origin.caller.sessionID }
        return SessionLineage.callerID(params["from_session"]?.stringValue)
    }

    // MARK: - create_manager

    /// `create-manager` in its MCP mode (`create_manager`).
    ///
    /// `create` is the handler's ordinary body, run with the guarded params:
    /// `prompt` (marked), `name`, `workspace` and `agent_kind`, and never
    /// `from_session`. The result gains `marked_as`.
    public nonisolated static func createManager(
        origin: MCPWriteOrigin,
        params: [String: JSONValue],
        limiter: MCPRateLimiter,
        create: @Sendable ([String: JSONValue]) async throws -> [String: JSONValue]
    ) async throws -> [String: JSONValue] {
        let prompt = params["prompt"]?.stringValue
        do {
            try admitSpawn(origin, limiter: limiter)
            let guarded: [String: JSONValue]
            do {
                guarded = try MCPSpawnGuard.createManagerParams(params, caller: origin.caller)
            } catch let error as MCPSpawnGuard.Refusal {
                throw Refusal(message: error.message)
            }
            var result = try await create(guarded)
            let marker = MCPRemoteMarker.prefix(for: origin.caller)
            result["marked_as"] = .string(marker.trimmingCharacters(in: .whitespaces))
            let id = result["session_id"]?.stringValue.flatMap(UUID.init(uuidString:))
            let seeded = result["seeded"]?.boolValue == true
            audit(origin, sessionID: id, text: prompt, outcome: "created",
                  extra: [("seeded", seeded ? "true" : "false")])
            return result
        } catch {
            audit(origin, sessionID: nil, text: prompt, outcome: refusedOutcome(error))
            throw error
        }
    }

    // MARK: - start_work

    /// `work-on-issue` in its MCP mode (`start_work`).
    ///
    /// Types the fixed `/crow-workspace [--explore] <canonical url>` line
    /// (``workspaceLaunchCommand(urls:explore:)``, the board's own) into the
    /// primary Manager, as `work-on-issue` always has, but only when the
    /// operator hasn't blocked the primary from MCP writes and its agent owns
    /// the pane: on a shell, the line would run as a command.
    ///
    /// `deliverText` must throw when tmux doesn't take the text, so a failed
    /// paste is refused and audited as such rather than reported as `typed`.
    /// Production passes `TerminalRouter.deliver`, never the fire-and-forget
    /// `TerminalRouter.send`; tests, which have no tmux, stub it.
    public static func startWork(
        origin: MCPWriteOrigin,
        params: [String: JSONValue],
        config: AppConfig,
        appState: AppState,
        limiter: MCPRateLimiter,
        paneCommands: [UUID: String]?,
        deliverText: (SessionTerminal, String) throws -> Void = { try TerminalRouter.deliver($0, text: $1) }
    ) throws -> [String: JSONValue] {
        let explore = params["explore"]?.boolValue == true
        var canonical: String?
        do {
            let (url, _) = try startWorkPreflight(
                origin: origin, params: params, config: config, appState: appState, limiter: limiter)
            canonical = url
            guard let primary = appState.sessions.first(where: { $0.id == AppState.managerSessionID }) else {
                throw Refusal(message: "The primary Manager isn't running. Start Crow's Manager first.")
            }
            let (terminal, _) = try agentPane(
                session: primary, appState: appState, paneCommands: paneCommands, allowWaiting: false)
            do {
                try deliverText(terminal, workspaceLaunchCommand(urls: [url], explore: explore))
            } catch {
                throw Refusal(message: "The command did not reach the primary Manager: \(error)")
            }
            audit(origin, sessionID: AppState.managerSessionID, text: nil, outcome: "typed",
                  extra: [("url", url), ("explore", explore ? "true" : "false")])
            return ["ok": .bool(true), "url": .string(url), "explore": .bool(explore)]
        } catch {
            audit(origin, sessionID: AppState.managerSessionID, text: nil, outcome: refusedOutcome(error),
                  extra: canonical.map { [("url", $0)] } ?? [])
            throw error
        }
    }

    /// The guards both `start_work` routes share: the spawn budget (counted
    /// first), the issue URL, and the primary's opt-out. Returns the
    /// canonical URL and the primary Manager.
    private static func startWorkPreflight(
        origin: MCPWriteOrigin, params: [String: JSONValue], config: AppConfig, appState: AppState,
        limiter: MCPRateLimiter
    ) throws -> (url: String, primary: Session) {
        try admitSpawn(origin, limiter: limiter)
        let url = try spawnURL(params, expecting: .issue, config: config).canonical
        guard let primary = appState.sessions.first(where: { $0.id == AppState.managerSessionID }) else {
            throw Refusal(message: "The primary Manager isn't running. Start Crow's Manager first.")
        }
        if primary.mcpWritesBlocked {
            throw Refusal(message:
                "The operator has blocked MCP writes to the primary Manager, so start_work can't type into it. "
                + "They can unblock it in Crow.")
        }
        return (url, primary)
    }

    /// `start_work` for a primary Manager on the SDK runtime (crow#1634).
    /// The same budget, URL rules, opt-out and audit as ``startWork``; in
    /// place of the agent-pane check, the SDK one `send_prompt` uses (its
    /// runner attached, no approval or question open, no usage limit), and
    /// the line goes as one queued turn with a command id.
    public static func startWorkOnRuntime(
        origin: MCPWriteOrigin,
        params: [String: JSONValue],
        config: AppConfig,
        appState: AppState,
        limiter: MCPRateLimiter,
        router: AgentInputRouter
    ) async throws -> [String: JSONValue] {
        let explore = params["explore"]?.boolValue == true
        var canonical: String?
        do {
            let (url, primary) = try startWorkPreflight(
                origin: origin, params: params, config: config, appState: appState, limiter: limiter)
            canonical = url
            try runtimeRefusal(session: primary, router: router, tool: "start_work")
            let receipt: AgentInputReceipt
            do {
                receipt = try await router.deliver(
                    sessionID: primary.id, text: workspaceLaunchCommand(urls: [url], explore: explore),
                    mode: .queue, origin: .mcp)
            } catch {
                throw Refusal(message: "The command did not reach the primary Manager: \(error.localizedDescription)")
            }
            audit(origin, sessionID: AppState.managerSessionID, text: nil, outcome: "sent",
                  extra: [("url", url), ("explore", explore ? "true" : "false")])
            var result: [String: JSONValue] = ["ok": .bool(true), "url": .string(url), "explore": .bool(explore)]
            result.merge(receipt.json) { $1 }
            return result
        } catch {
            audit(origin, sessionID: AppState.managerSessionID, text: nil, outcome: refusedOutcome(error),
                  extra: canonical.map { [("url", $0)] } ?? [])
            throw error
        }
    }

    /// `start_work` while deterministic dispatch is on (crow#1804): the same
    /// budget (counted first), URL rules, primary opt-out and one audit line
    /// as ``startWork``, but the canonical URL goes to `dispatch`, crowd's
    /// `start-work`, and nothing is typed into the primary. The primary need
    /// not be running, and its pane isn't checked: nothing reaches it.
    ///
    /// The audit outcome is `dispatched` (or `already_dispatching`), not
    /// `typed`: the setup runs after the answer, and its own result goes to
    /// `crowd-automation.log`.
    public static func startWorkDispatched(
        origin: MCPWriteOrigin,
        params: [String: JSONValue],
        config: AppConfig,
        appState: AppState,
        limiter: MCPRateLimiter,
        dispatch: (_ url: String, _ explore: Bool) async -> DispatchAck
    ) async throws -> [String: JSONValue] {
        let explore = params["explore"]?.boolValue == true
        var canonical: String?
        do {
            try admitSpawn(origin, limiter: limiter)
            let url = try spawnURL(params, expecting: .issue, config: config).canonical
            canonical = url
            // The operator's "no MCP writes" choice on the primary still stops
            // start_work, as it did when the line was typed there.
            if appState.sessions.first(where: { $0.id == AppState.managerSessionID })?.mcpWritesBlocked == true {
                throw Refusal(message:
                    "The operator has blocked MCP writes to the primary Manager, which also stops start_work. "
                    + "They can unblock it in Crow.")
            }
            let ack = await dispatch(url, explore)
            audit(origin, sessionID: nil, text: nil, outcome: ack.rawValue,
                  extra: [("url", url), ("explore", explore ? "true" : "false")])
            return [
                "ok": .bool(true), "url": .string(url), "explore": .bool(explore),
                "route": .string("start-work"), "status": .string(ack.rawValue),
            ]
        } catch {
            audit(origin, sessionID: nil, text: nil, outcome: refusedOutcome(error),
                  extra: canonical.map { [("url", $0)] } ?? [])
            throw error
        }
    }

    // MARK: - explore_todo / ticket_todo

    /// `todo-explore` or `todo-ticket` in its MCP mode (`explore_todo`,
    /// `ticket_todo`; #1496, ADR 0019 CROW-1561 decision 4(b)).
    ///
    /// Spawn tools like the three above: the shared 3-an-hour budget (3c),
    /// checked first so every call counts, and one audit line per call (3a)
    /// with the item's text hashed. ``ScratchManagerOpen/open`` does the rest
    /// in its MCP mode: the item's text, note and tags marked in the brief
    /// (3b), and on the live-Manager path the 3d opt-out, the 3e primary rule
    /// and the agent-pane check before the pointer is typed.
    public nonisolated static func dispatchTodo(
        origin: MCPWriteOrigin,
        mode: ScratchManagerOpen.Mode,
        params: [String: JSONValue],
        repo: TodoRepository,
        appState: AppState,
        devRoot: String,
        config: @Sendable () -> AppConfig,
        limiter: MCPRateLimiter,
        effects: ScratchManagerOpen.Effects?,
        mcp: ScratchManagerOpen.MCP
    ) async throws -> [String: JSONValue] {
        let todoID = (params["todo_id"]?.stringValue).flatMap(UUID.init(uuidString:))
        let text = todoID.flatMap { repo.find(id: $0)?.text }
        var extra: [(String, String)] = [("todo", todoID?.uuidString ?? "-")]
        do {
            try admitSpawn(origin, limiter: limiter)
            let result = try await ScratchManagerOpen.open(
                mode: mode, params: params, repo: repo, appState: appState, devRoot: devRoot,
                config: config, effects: effects, mcp: mcp)
            let sessionID = result["session_id"]?.stringValue.flatMap(UUID.init(uuidString:))
            let outcome: String
            if result["already_dispatched"]?.boolValue == true {
                outcome = "already_dispatched"
            } else if result["name"] == nil {
                outcome = "typed"  // the pointer, into the item's live Manager
            } else {
                outcome = "created"
                extra.append(("seeded", result["seeded"]?.boolValue == true ? "true" : "false"))
            }
            audit(origin, sessionID: sessionID, text: text, outcome: outcome, extra: extra)
            return result
        } catch {
            audit(origin, sessionID: nil, text: text, outcome: refusedOutcome(error), extra: extra)
            throw error
        }
    }

    // MARK: - start_review

    /// `start-review` in its MCP mode (`start_review`): a GitHub pull request
    /// in a tracked repository, opened by its canonical URL. `start` is the
    /// handler's kickoff, which clones the pull request and spawns the review
    /// agent, and returns its session id (or nil when it couldn't).
    /// `refusal` is asked after a nil: the kickoff's reason, when it is one the
    /// caller may read (``ReviewKickoffFailure/isSelfReviewRefusal``).
    public nonisolated static func startReview(
        origin: MCPWriteOrigin,
        params: [String: JSONValue],
        config: AppConfig,
        limiter: MCPRateLimiter,
        refusal: @Sendable () -> ReviewKickoffFailure? = { nil },
        start: @Sendable (String) async -> UUID?
    ) async throws -> [String: JSONValue] {
        var canonical: String?
        do {
            try admitSpawn(origin, limiter: limiter)
            let url = try spawnURL(params, expecting: .pullRequest, config: config).canonical
            canonical = url
            guard let id = await start(url) else {
                throw Refusal(message: ReviewKickoffFailure.message(prURL: url, failure: refusal()))
            }
            audit(origin, sessionID: id, text: nil, outcome: "started", extra: [("url", url)])
            return ["session_id": .string(id.uuidString), "url": .string(url)]
        } catch {
            audit(origin, sessionID: nil, text: nil, outcome: refusedOutcome(error),
                  extra: canonical.map { [("url", $0)] } ?? [])
            throw error
        }
    }
}
