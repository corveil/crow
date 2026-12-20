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
/// malformed request is an RPC error. Nothing routes here yet: #1802's second
/// sub-ticket sends the board, Scratch and MCP entry points through it behind
/// an experimental flag.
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
                let liveIO = io ?? StartWorkIO.live(jiraAuthorization: {
                    config.jiraCredential.flatMap { JiraCredentialResolver.resolve($0) }
                })
                let result = await StartWorkRunner(devRoot: devRoot, config: config, io: liveIO).run(request)
                let status = result["status"]?.stringValue ?? "?"
                let detail = status == "ok"
                    ? (result["session_id"]?.stringValue ?? "")
                    : "\(result["step"]?.stringValue ?? ""): \(result["message"]?.stringValue?.prefix(200) ?? "")"
                CrowLog.automation("start-work \(request.url): \(status) \(detail)")
                return result
            }
        },
    ]
    return handlers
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
    return StartWorkRequest(
        url: url, explore: try flag("explore"), unattended: try flag("unattended"), runtime: runtime)
}
