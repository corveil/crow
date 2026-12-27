import CrowCore
import CrowIPC
import Foundation

/// Which door a request came through, for the few methods only a person at
/// Crow's web UI may call (crow#2014).
enum RPCCaller {
    /// Set around a request that arrived over the `/rpc` WebSocket, which is
    /// the web UI's. The `crow` CLI, and so an agent, comes in over the Unix
    /// socket or `POST /rpc`, where it stays false.
    @TaskLocal static var isWebUI = false
}

/// Noticing an AWS sign-in (crow#2014, ``AWSSignInService``).
///
/// - `get-aws-sign-in` (read): the profiles and the waits. Runs nothing.
/// - `aws-check {profile}`: ask AWS about an added profile now.
/// - `aws-wait {session_id, profile, steps}` and `aws-wait-cancel
///   {session_id, profile?}`: what `crow aws wait` and `crow aws cancel-wait` call.
/// - `aws-profile-set {name, account}` and `aws-profile-remove {name}`: the
///   operator's, from Settings on this machine (local-only).
/// - `aws-login-start {profile, mode}` → `{flow_id, url, code}` and
///   `aws-login-cancel {flow_id}`: the Inbox's sign-in buttons. `mode` is
///   `browser` (this machine's browser; local-only) or `device` (a link and a
///   code for any device).
///
/// The last four have no `crow` verb and answer only the web UI
/// (``RPCCaller/isWebUI``): an agent can't add a profile, change its account,
/// or be handed a sign-in link. That stops a mistake, not a determined agent
/// running as the operator, which could open the WebSocket itself.
///
/// Always registered, so the parity ledger doesn't depend on wiring.
enum AWSSignInRPC {
    static let loginStartMethod = "aws-login-start"

    static let webOnlyMessage =
        "Only the operator does this, in Crow's web UI: AWS profiles are in Settings → Integrations → AWS, and a "
        + "sign-in starts from the Inbox."

    /// Why a remote peer can't start this sign-in, nil when it can: `browser`
    /// opens a window on this machine.
    static func remoteDenial(_ request: JSONRPCRequest) -> String? {
        request.params?["mode"]?.stringValue == AWSSignIn.Mode.browser.rawValue
            ? "signing in to AWS in this machine's browser is local-only" : nil
    }
}

func makeAWSSignInHandlers(service: AWSSignInService?) -> [String: CommandRouter.Handler] {
    @Sendable func requireService() throws -> AWSSignInService {
        guard let service else { throw DaemonRPCError.applicationError("AWS sign-in isn't running in this crowd.") }
        return service
    }
    @Sendable func requireWebUI() throws {
        guard RPCCaller.isWebUI else { throw DaemonRPCError.applicationError(AWSSignInRPC.webOnlyMessage) }
    }
    @Sendable func string(_ params: [String: JSONValue], _ key: String) throws -> String {
        guard let value = params[key]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines), !value.isEmpty
        else { throw DaemonRPCError.invalidParams("\(key) is required") }
        return value
    }
    @Sendable func sessionID(_ params: [String: JSONValue]) throws -> UUID {
        guard let id = UUID(uuidString: try string(params, "session_id")) else {
            throw DaemonRPCError.invalidParams("session_id must be a UUID")
        }
        return id
    }
    return [
        "get-aws-sign-in": { _ in
            try await requireService().statusJSON()
        },
        "aws-check": { params in
            let service = try requireService()
            let name = try await service.check(profile: string(params, "profile"))
            return await service.standingJSON(name)
        },
        "aws-wait": { params in
            let service = try requireService()
            let session = try sessionID(params)
            guard let raw = params["steps"]?.arrayValue else {
                throw DaemonRPCError.invalidParams(AWSSignIn.badStepsMessage)
            }
            let steps = raw.compactMap(\.stringValue)
            guard steps.count == raw.count else { throw DaemonRPCError.invalidParams(AWSSignIn.badStepsMessage) }
            let name = try string(params, "profile")
            let waits = try await service.wait(sessionID: session, profile: name, steps: steps)
            var reply = await service.standingJSON(name)
            reply["session_id"] = .string(session.uuidString)
            reply["waiting"] = .bool(waits)
            return reply
        },
        "aws-wait-cancel": { params in
            let service = try requireService()
            let session = try sessionID(params)
            var name: String?
            if let raw = params["profile"], raw != .null { name = try string(params, "profile") }
            let gone = try await service.cancelWait(sessionID: session, profile: name)
            return [
                "session_id": .string(session.uuidString),
                "cancelled": .array(gone.map { .string($0) }),
            ]
        },
        "aws-profile-set": { params in
            try requireWebUI()
            let service = try requireService()
            try await service.setProfile(name: string(params, "name"), account: string(params, "account"))
            return await service.statusJSON()
        },
        "aws-profile-remove": { params in
            try requireWebUI()
            let service = try requireService()
            let removed = try await service.removeProfile(name: string(params, "name"))
            return await service.statusJSON().merging(["removed": .bool(removed)]) { $1 }
        },
        "aws-login-start": { params in
            try requireWebUI()
            let service = try requireService()
            guard let mode = AWSSignIn.Mode(rawValue: try string(params, "mode")) else {
                throw DaemonRPCError.invalidParams("mode must be browser or device")
            }
            let start = try await service.startLogin(profile: string(params, "profile"), mode: mode)
            return [
                "flow_id": .string(start.flowID),
                "url": .string(start.link),
                "code": start.code.map { .string($0) } ?? .null,
            ]
        },
        "aws-login-cancel": { params in
            try requireWebUI()
            let service = try requireService()
            return ["cancelled": .bool(await service.cancelLogin(flowID: try string(params, "flow_id")))]
        },
    ]
}
