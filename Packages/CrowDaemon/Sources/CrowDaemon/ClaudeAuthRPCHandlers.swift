import CrowCore
import CrowIPC
import Foundation

/// Claude sign-in and account status for Agent SDK sessions (crow#1616).
///
/// - `claude-auth-status` — read. Every Claude account (the default, plus one
///   per distinct workspace `CLAUDE_CONFIG_DIR`), each with `signed_in`,
///   `method`, `label`, `email` and plan `usage`. Cached for a minute;
///   `refresh: true` re-checks. `crow agents auth-status` and Settings →
///   Integrations read it.
/// - `claude-auth-login-start {account, method, callback}` → `{flow_id, url,
///   accepts_code}`: runs `claude auth login --<method>` and returns its link.
/// - `claude-auth-login-code {flow_id, code}`: the one-time code, to the CLI's
///   stdin, once.
/// - `claude-auth-login-cancel {flow_id}` and `claude-auth-logout {account}`.
///
/// The four writes have no `crow` verb: the CLI path is Claude Code's own
/// `claude auth login` / `claude auth logout`, which these run unmodified.
/// They are not local-only, so a phone can sign in: crowd never sees a
/// credential, and Claude Code writes it on the host. A remote peer always
/// gets `callback: client` (``forRemotePeer(_:)``).
///
/// Always registered so the parity ledger doesn't depend on wiring; a router
/// built without the service (tests) answers with an application error.
enum ClaudeAuthRPC {
    static let statusMethod = "claude-auth-status"
    static let loginStartMethod = "claude-auth-login-start"
    static let loginCodeMethod = "claude-auth-login-code"
    static let loginCancelMethod = "claude-auth-login-cancel"
    static let logoutMethod = "claude-auth-logout"

    /// A browser that isn't on crowd's own machine can't reach the CLI's
    /// localhost callback, so its sign-in always takes a pasted code, whatever
    /// it asked for.
    static func forRemotePeer(_ request: JSONRPCRequest) -> JSONRPCRequest {
        guard request.method == loginStartMethod else { return request }
        var params = request.params ?? [:]
        params["callback"] = .string(ClaudeAuth.Callback.client.rawValue)
        return JSONRPCRequest(id: request.id, method: request.method, params: params)
    }
}

func makeClaudeAuthHandlers(service: ClaudeAuthService?) -> [String: CommandRouter.Handler] {
    @Sendable func requireService() throws -> ClaudeAuthService {
        guard let service else {
            throw DaemonRPCError.applicationError("Claude sign-in isn't running in this crowd.")
        }
        return service
    }
    @Sendable func string(_ params: [String: JSONValue], _ key: String) throws -> String {
        guard let value = params[key]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines),
              !value.isEmpty else {
            throw DaemonRPCError.invalidParams("\(key) is required")
        }
        return value
    }
    return [
        "claude-auth-status": { params in
            try await mapRPCError {
                let service = try requireService()
                if let raw = params["refresh"], raw != .null, raw.boolValue == nil {
                    throw DaemonRPCError.invalidParams("refresh must be true or false")
                }
                return await service.statusJSON(refresh: params["refresh"]?.boolValue ?? false)
            }
        },
        "claude-auth-login-start": { params in
            try await mapRPCError {
                let service = try requireService()
                let account = try string(params, "account")
                let method: ClaudeAuth.Method
                if let raw = params["method"], raw != .null {
                    guard let parsed = raw.stringValue.flatMap(ClaudeAuth.Method.init(rawValue:)) else {
                        throw DaemonRPCError.invalidParams("method must be claudeai, console or sso")
                    }
                    method = parsed
                } else {
                    method = .default
                }
                var callback = ClaudeAuth.Callback.client
                if let raw = params["callback"], raw != .null {
                    guard let parsed = raw.stringValue.flatMap(ClaudeAuth.Callback.init(rawValue:)) else {
                        throw DaemonRPCError.invalidParams("callback must be server or client")
                    }
                    callback = parsed
                }
                let start = try await service.startLogin(accountID: account, method: method, callback: callback)
                return [
                    "flow_id": .string(start.flowID),
                    "url": .string(start.url),
                    "accepts_code": .bool(start.acceptsCode),
                ]
            }
        },
        "claude-auth-login-code": { params in
            try await mapRPCError {
                let service = try requireService()
                let flow = try string(params, "flow_id")
                // The code itself is never echoed, in a result or an error.
                guard let code = params["code"]?.stringValue else {
                    throw DaemonRPCError.invalidParams(ClaudeAuth.badCodeMessage)
                }
                try await service.submitCode(flowID: flow, code: code)
                return ["accepted": .bool(true)]
            }
        },
        "claude-auth-login-cancel": { params in
            try await mapRPCError {
                let service = try requireService()
                let flow = try string(params, "flow_id")
                return ["cancelled": .bool(await service.cancel(flowID: flow))]
            }
        },
        "claude-auth-logout": { params in
            try await mapRPCError {
                let service = try requireService()
                let account = try string(params, "account")
                try await service.logout(accountID: account)
                return ["signed_out": .bool(true)]
            }
        },
    ]
}
