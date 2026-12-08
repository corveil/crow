import CrowCore
import CrowIPC
import Foundation

/// The Agent SDK runtime's host check (crow#1615).
///
/// - `agent-runtime-status` — read. Whether crowd ships the bundle (protocol,
///   SDK and Claude Code versions), and whether this host's `node` and
///   `claude` can run it, with a `ready` verdict. Cached; `refresh: true`
///   reruns the check (`node --version` and `claude --version`, up to 20 s).
///   No absolute paths, like `agents list`. `crow agents runtime-status` and
///   Settings → About read it.
///
/// Always registered so the parity ledger doesn't depend on wiring; a router
/// built without the service (tests) answers with an application error.
func makeAgentRuntimeHandlers(status: AgentRuntimeStatusService?) -> [String: CommandRouter.Handler] {
    [
        "agent-runtime-status": { params in
            try await mapRPCError {
                guard let status else {
                    throw DaemonRPCError.applicationError("The Agent SDK runtime check isn't running in this crowd.")
                }
                if let raw = params["refresh"], raw != .null, raw.boolValue == nil {
                    throw DaemonRPCError.invalidParams("refresh must be true or false")
                }
                return await status.status(refresh: params["refresh"]?.boolValue ?? false).json
            }
        },
    ]
}
