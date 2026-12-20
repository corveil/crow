import CrowCore
import CrowEngine
import CrowIPC
import Foundation

/// The web client's diagnostic log (crow#1801): `web-diag`, the batch append
/// `web-diag.js` sends about once a minute (and at once on a WebGL context
/// loss), and `list-web-diag` (`crow web-diag tail`). Bodies in `WebDiagRPC`.
///
/// Not gated in `RPCWebSocketHandler.localOnlyDenial`: the client that most
/// needs it is an iPad, never a local peer. The events carry counts, ids and
/// timings only, and the log is size-capped, so a remote writer can't fill the
/// disk. Nil `log` (a test router): both answer with an application error.
func makeWebDiagHandlers(log: WebDiagLog?) -> [String: CommandRouter.Handler] {
    let handlers: [String: CommandRouter.Handler] = [
        "web-diag": { params in
            try await mapRPCError {
                guard let log else { throw RPCError.applicationError("The web diagnostic log is off in this crowd") }
                return try WebDiagRPC.ingest(params, log: log)
            }
        },
        "list-web-diag": { params in
            try await mapRPCError {
                guard let log else { throw RPCError.applicationError("The web diagnostic log is off in this crowd") }
                return try WebDiagRPC.list(params, log: log)
            }
        },
    ]
    return handlers
}
