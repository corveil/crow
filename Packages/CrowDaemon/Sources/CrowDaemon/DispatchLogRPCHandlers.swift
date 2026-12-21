import CrowCore
import CrowEngine
import CrowIPC
import Foundation

/// `list-dispatch-log` (crow#1805): the deterministic dispatch log, newest
/// first, and whether the primary Manager is locked. The web client's locked
/// Manager view reads it, and so does `crow dispatch-log`. Body in
/// `DispatchLogRPC`.
///
/// Nil `log` (a test router): an application error.
func makeDispatchLogHandlers(log: DispatchLog?, devRoot: String) -> [String: CommandRouter.Handler] {
    let handlers: [String: CommandRouter.Handler] = [
        "list-dispatch-log": { params in
            try await mapRPCError {
                guard let log else { throw RPCError.applicationError("The dispatch log is off in this crowd") }
                return try DispatchLogRPC.list(params, log: log, locked: PrimaryManagerLock.isOn(devRoot: devRoot))
            }
        },
    ]
    return handlers
}
