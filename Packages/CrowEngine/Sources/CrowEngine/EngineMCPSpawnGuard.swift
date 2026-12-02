import CrowCore
import CrowIPC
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
///   shell, in the pane it types into (3e).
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
            try admitSpawn(origin, limiter: limiter)
            let url = try spawnURL(params, expecting: .issue, config: config).canonical
            canonical = url
            guard let primary = appState.sessions.first(where: { $0.id == AppState.managerSessionID }) else {
                throw Refusal(message: "The primary Manager isn't running. Start Crow's Manager first.")
            }
            if primary.mcpWritesBlocked {
                throw Refusal(message:
                    "The operator has blocked MCP writes to the primary Manager, so start_work can't type into it. "
                    + "They can unblock it in Crow.")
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

    // MARK: - start_review

    /// `start-review` in its MCP mode (`start_review`): a GitHub pull request
    /// in a tracked repository, opened by its canonical URL. `start` is the
    /// handler's kickoff, which clones the pull request and spawns the review
    /// agent, and returns its session id (or nil when it couldn't).
    public nonisolated static func startReview(
        origin: MCPWriteOrigin,
        params: [String: JSONValue],
        config: AppConfig,
        limiter: MCPRateLimiter,
        start: @Sendable (String) async -> UUID?
    ) async throws -> [String: JSONValue] {
        var canonical: String?
        do {
            try admitSpawn(origin, limiter: limiter)
            let url = try spawnURL(params, expecting: .pullRequest, config: config).canonical
            canonical = url
            guard let id = await start(url) else {
                throw Refusal(message: "Could not start a review for \(url)")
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
