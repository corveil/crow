import CrowCore
import CrowIPC
import Foundation

/// `spawn-child` in its MCP mode (`spawn_child`, crow#1823), under
/// `sessions:spawn` with the same guards as the other spawn tools:
///
/// - the shared budget of 3 starts an hour per grant, counted first (3c);
/// - one audit line per call, whatever the outcome (3a);
/// - `task` checked as a prompt is and marked `[via MCP: …] ` (3b);
/// - `pr_url` re-parsed, rebuilt from its parts, and tracked by a configured
///   workspace (3g);
/// - the parent's `mcpWritesBlocked` opt-out (3d). The parent is
///   `parent_session_id` when the caller names one, else the stdio caller's
///   own session (crow#1820). A token or OAuth caller that names none starts
///   a top-level session.
extension EngineMCPGuard {
    /// `spawn` is the handler's ordinary spawn, run with the guarded request.
    public static func spawnChild(
        origin: MCPWriteOrigin,
        params: [String: JSONValue],
        config: AppConfig,
        appState: AppState,
        limiter: MCPRateLimiter,
        spawn: (ChildSpawnRequest) async throws -> [String: JSONValue]
    ) async throws -> [String: JSONValue] {
        let task = params["task"]?.stringValue
        var extra: [(String, String)] = []
        do {
            try admitSpawn(origin, limiter: limiter)
            var request: ChildSpawnRequest
            // An MCP caller doesn't pick how much the agent may do unasked:
            // the child starts as `crow spawn-child` with no options would
            // (crow#1988).
            if let key = AgentStartChoice.paramKeys.first(where: { params[$0].map { $0 != .null } ?? false }) {
                throw Refusal(message: "spawn_child takes no \(key): the child's agent and its mode are Crow's to pick.")
            }
            do {
                request = try ChildSpawn.request(from: params)
            } catch let refusal as ChildSpawnRefusal {
                throw Refusal(message: refusal.message)
            }
            if request.parentSessionID == nil { request.parentSessionID = origin.caller.sessionID }
            switch request.work {
            case .task(let repo, let text):
                if let problem = MCPSpawnGuard.promptProblem(text) { throw Refusal(message: "task: " + problem) }
                request.work = .task(repo: repo, text: MCPRemoteMarker.mark(text, caller: origin.caller))
            case .pr(let raw):
                let url: String
                do {
                    url = try MCPSpawnURL.tracked(raw, expecting: .pullRequest, config: config).canonical
                } catch let error as MCPSpawnURL.Refusal {
                    throw Refusal(message: error.message)
                }
                request.work = .pr(url: url)
                extra.append(("url", url))
            }
            if let workspace = request.workspace, let problem = MCPSpawnGuard.workspaceProblem(workspace) {
                throw Refusal(message: problem)
            }
            if let parentID = request.parentSessionID {
                extra.append(("parent", parentID.uuidString))
                guard let parent = appState.sessions.first(where: { $0.id == parentID }) else {
                    throw Refusal(message: "No session \(parentID.uuidString) to be the parent.")
                }
                if parent.mcpWritesBlocked {
                    throw Refusal(message:
                        "The operator has blocked MCP writes to \(parent.name), so spawn_child can't start a child "
                        + "of it. They can unblock it in Crow.")
                }
            }
            var result = try await spawn(request)
            result["marked_as"] = .string(
                MCPRemoteMarker.prefix(for: origin.caller).trimmingCharacters(in: .whitespaces))
            let id = result["session_id"]?.stringValue.flatMap(UUID.init(uuidString:))
            audit(origin, sessionID: id, text: task, outcome: "created", extra: extra)
            return result
        } catch {
            audit(origin, sessionID: nil, text: task, outcome: refusedOutcome(error), extra: extra)
            throw error
        }
    }
}
