import CrowCore
import CrowEngine
import CrowIPC
import CrowPersistence
import Foundation

/// The daemon's router, set once it is built. The dispatch service is made
/// before the router (whose `machine-dispatch-approve` calls it), and calls
/// back into the router to start sessions.
final class DispatchRouterBox: @unchecked Sendable {
    private let lock = NSLock()
    private var _router: CommandRouter?

    var router: CommandRouter? {
        get { lock.lock(); defer { lock.unlock() }; return _router }
        set { lock.lock(); _router = newValue; lock.unlock() }
    }
}

extension MachineDispatchService.Effects {
    /// crowd's own: RPCs through its router, sessions from `appState`, and
    /// the run recorded on the session in memory and in the one shared store.
    static func live(appState: AppState, store: JSONStore, router: DispatchRouterBox) -> Self {
        Self(
            invoke: { method, params in
                guard let router = router.router else {
                    throw DispatchRPCFailure(message: "crowd's RPC router isn't ready yet")
                }
                let response = await router.handle(request: JSONRPCRequest(id: 0, method: method, params: params))
                if let error = response.error { throw DispatchRPCFailure(message: error.message) }
                return response.result ?? [:]
            },
            findWorkSession: { url, since in
                await MainActor.run {
                    MachineDispatchService.workSession(for: url, since: since, in: appState.sessions)
                }
            },
            sessionName: { id in
                await MainActor.run { appState.sessions.first { $0.id == id }?.name }
            },
            sessionForRun: { runID in
                await MainActor.run {
                    appState.sessions.first { $0.dispatchRunID == runID }.map { ($0.id, $0.name) }
                }
            },
            mark: { id, runID, requestedBy in
                await MainActor.run {
                    if let idx = appState.sessions.firstIndex(where: { $0.id == id }) {
                        appState.sessions[idx].dispatchRunID = runID
                        appState.sessions[idx].dispatchRequestedBy = requestedBy
                    }
                    store.mutate { data in
                        if let idx = data.sessions.firstIndex(where: { $0.id == id }) {
                            data.sessions[idx].dispatchRunID = runID
                            data.sessions[idx].dispatchRequestedBy = requestedBy
                        }
                    }
                }
            })
    }
}

extension MachineDispatchService {
    /// The newest unmarked work session on issue `url` created at or after
    /// `since`: the one `work-on-issue` set up for a dispatched run. URLs are
    /// compared in their canonical form.
    static func workSession(for url: String, since: Date, in sessions: [Session]) -> (id: UUID, name: String)? {
        sessions
            .filter { session in
                session.kind == .work && session.dispatchRunID == nil && session.createdAt >= since
                    && session.ticketURL.map { canonicalIssueURL($0) == url } == true
            }
            .max { $0.createdAt < $1.createdAt }
            .map { ($0.id, $0.name) }
    }

    static func canonicalIssueURL(_ raw: String) -> String {
        (try? MCPSpawnURL.parse(raw, expecting: .issue).canonical) ?? raw
    }
}
