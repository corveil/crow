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
    /// crowd's own: RPCs through its router, sessions from `appState`, the
    /// run recorded on the session in memory and in the one shared store,
    /// and `start-work`'s outcomes from deterministic dispatch's log.
    static func live(
        appState: AppState, store: JSONStore, router: DispatchRouterBox, devRoot: String, dispatchLog: DispatchLog
    ) -> Self {
        Self(
            invoke: { method, params in
                guard let router = router.router else {
                    throw DispatchRPCFailure(message: "crowd's RPC router isn't ready yet")
                }
                let response = await router.handle(request: JSONRPCRequest(id: 0, method: method, params: params))
                if let error = response.error { throw DispatchRPCFailure(message: error.message) }
                return response.result ?? [:]
            },
            findWorkSession: { url, since, workspace in
                await MainActor.run {
                    MachineDispatchService.workSession(
                        for: url, since: since, workspace: workspace, devRoot: devRoot,
                        in: appState.sessions, worktrees: appState.worktrees)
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
            },
            setupFailure: { url, since, explore in
                MachineDispatchService.setupFailure(in: dispatchLog.entries(), url: url, since: since, explore: explore)
            })
    }
}

extension MachineDispatchService {
    /// The newest unmarked work session on issue `url` created at or after
    /// `since`, whose primary worktree is in `workspace`'s folder: the one
    /// `work-on-issue` set up for a dispatched run. URLs are compared in their
    /// canonical form.
    ///
    /// The folder is what decides a work session's workspace, and so its
    /// gateway. A session on the issue that opened in another workspace
    /// (whose gateway may be another org's) is never taken, so its id never
    /// goes back to the run's org; the run fails at the timeout instead. One
    /// with no worktree registered yet is looked at again on the next poll.
    static func workSession(
        for url: String, since: Date, workspace: String, devRoot: String,
        in sessions: [Session], worktrees: [UUID: [SessionWorktree]]
    ) -> (id: UUID, name: String)? {
        sessions
            .filter { session in
                session.kind == .work && session.dispatchRunID == nil && session.createdAt >= since
                    && session.ticketURL.map { canonicalIssueURL($0) == url } == true
                    && opened(in: workspace, worktrees: worktrees[session.id] ?? [], devRoot: devRoot)
            }
            .max { $0.createdAt < $1.createdAt }
            .map { ($0.id, $0.name) }
    }

    /// Whether a session's primary worktree (else its first) lies in
    /// `workspace`'s folder under `devRoot`. Case-insensitive, as APFS is.
    static func opened(in workspace: String, worktrees: [SessionWorktree], devRoot: String) -> Bool {
        guard let tree = worktrees.first(where: \.isPrimary) ?? worktrees.first,
              let folder = SessionService.workspaceName(forWorktreePath: tree.worktreePath, devRoot: devRoot)
        else { return false }
        return folder.lowercased() == workspace.lowercased()
    }

    /// The newest `start-work` failure in `entries` on issue `url` (explore
    /// or not) at or after `since` that a dispatched run started (MCP) and
    /// that went to no fallback Manager: its step and message.
    static func setupFailure(
        in entries: [DispatchLogEntry], url: String, since: Date, explore: Bool
    ) -> (step: String, message: String?)? {
        entries
            .first { entry in
                entry.at >= since && entry.status != "ok" && entry.noFallbackReason != nil
                    && entry.explore == explore && entry.origin == DispatchOrigin.mcp.rawValue
                    && canonicalIssueURL(entry.url) == url
            }
            .map { ($0.step ?? "start-work", $0.message) }
    }

    static func canonicalIssueURL(_ raw: String) -> String {
        (try? MCPSpawnURL.parse(raw, expecting: .issue).canonical) ?? raw
    }
}
