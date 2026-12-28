import CrowCore
import CrowEngine
import CrowIPC
import Foundation

/// `list-dispatch-log` (crow#1805): the dispatch log, newest first. The web
/// client's dispatch log page reads it, and so does `crow dispatch-log`. Body
/// in `DispatchLogRPC`.
///
/// Nil `log` (a test router): an application error.
func makeDispatchLogHandlers(log: DispatchLog?) -> [String: CommandRouter.Handler] {
    let handlers: [String: CommandRouter.Handler] = [
        "list-dispatch-log": { params in
            try await mapRPCError {
                guard let log else { throw RPCError.applicationError("The dispatch log is off in this crowd") }
                return try DispatchLogRPC.list(params, log: log)
            }
        },
    ]
    return handlers
}
