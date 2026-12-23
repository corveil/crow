import CrowCore
import CrowEngine
import CrowIPC
import Foundation

/// The Agent SDK runtime's host check (crow#1615), and the SDK launch (crow#1622).
///
/// - `agent-runtime-status` — read. Whether crowd ships the bundle (protocol,
///   SDK and Claude Code versions), and whether this host's `node` and
///   `claude` can run it, with a `ready` verdict. Cached; `refresh: true`
///   reruns the check (`node --version` and `claude --version`, up to 20 s).
///   No absolute paths, like `agents list`. `crow agents runtime-status` and
///   Settings → Experimental read it.
/// - `start-agent` — write. Start an SDK session's runner in its primary
///   worktree and send the first prompt (`AgentRuntimeLaunch`). `crow
///   start-agent` and `setup.sh --runtime sdk` call it.
///
/// Always registered so the parity ledger doesn't depend on wiring; a router
/// built without the service or the supervisor (tests) answers with an
/// application error.
func makeAgentRuntimeHandlers(
    status: AgentRuntimeStatusService?,
    appState: AppState,
    agentRuntime: (any AgentRuntimeControl)?,
    launches: AgentLaunchLedger = .shared,
    // Where `start-agent` records its prompt as the session's kickoff
    // (crow#1812). Nil records nothing.
    sessionService: SessionService? = nil
) -> [String: CommandRouter.Handler] {
    [
        "agent-runtime-status": { params in
            try await mapRPCError {
                guard let status else {
                    throw DaemonRPCError.applicationError("The Agent SDK runtime check isn't running in this crowd.")
                }
                if let raw = params["refresh"], raw != .null, raw.boolValue == nil {
                    throw DaemonRPCError.invalidParams("refresh must be true or false")
                }
                // Codex's sign-in as of the probe the check started, and its
                // windows as of now (crow#1875): the probe's read and every
                // Codex session's updates since, not the cached check's. A
                // window that has reset since its reading is left out.
                return await status.statusWithAccount(refresh: params["refresh"]?.boolValue ?? false)
                    .json(codexUsage: status.codexUsage.snapshot(at: Date()))
            }
        },
        "start-agent": { params in
            guard let raw = params["session_id"]?.stringValue, let sessionID = UUID(uuidString: raw) else {
                throw DaemonRPCError.invalidParams("session_id must be a session UUID")
            }
            let prompt: String?
            switch params["prompt"] {
            case nil, .null?: prompt = nil
            case let value?:
                guard let text = value.stringValue else { throw DaemonRPCError.invalidParams("prompt must be a string") }
                prompt = text
            }
            guard let agentRuntime else {
                throw DaemonRPCError.applicationError("The SDK runtime supervisor isn't running in this crowd.")
            }
            let attention = await MainActor.run { sessionService?.attention }
            return try await AgentRuntimeLaunch.start(
                sessionID: sessionID, prompt: prompt, appState: appState, runtime: agentRuntime, ledger: launches,
                attention: attention)
        },
    ]
}
