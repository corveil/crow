import CrowCore
import CrowEngine
import CrowPersistence
import Foundation

/// crowd's handle on the SDK runtime's event store (CROW-1619).
///
/// crowd opens `agent-runtime.sqlite` beside `store.json` at startup when the
/// SDK runtime is on, or when an earlier run left the file behind, so a Crow
/// that never turned the runtime on gets no file. The store prunes at startup
/// and every 10 minutes, and drops the rows of sessions that are gone from
/// `store.json`. crowd closes it before it exits or re-execs, as it does the
/// telemetry database. The runners' events reach it through
/// `StoreAgentRuntimeEventSink`, and the browsers that follow a session read
/// it through `AgentEventHub` (#1620).
final class AgentEventStoreHost: Sendable {
    let store: AgentEventStore
    private let maintenance: Task<Void, Never>

    private init(store: AgentEventStore, maintenance: Task<Void, Never>) {
        self.store = store
        self.maintenance = maintenance
    }

    /// Opens the store in `directory` and starts its pruning, or returns nil
    /// when the runtime is off and there is no file, or when it won't open.
    static func start(
        directory: URL, sdkRuntimeEnabled: Bool,
        liveSessionIDs: @escaping @Sendable () -> Set<UUID>,
        log: (String) -> Void
    ) -> AgentEventStoreHost? {
        let file = directory.appendingPathComponent(AgentEventStore.fileName)
        guard sdkRuntimeEnabled || FileManager.default.fileExists(atPath: file.path) else { return nil }
        do {
            let store = try AgentEventStore(directory: directory)
            let maintenance = Task.detached {
                await store.runMaintenance(every: .seconds(600)) { liveSessionIDs() }
            }
            log("agent event store: \(file.path)")
            return AgentEventStoreHost(store: store, maintenance: maintenance)
        } catch {
            log("WARNING: agent event store unavailable at \(file.path) (\(error))")
            return nil
        }
    }

    /// Stops the pruning and closes the database.
    func stop() async {
        maintenance.cancel()
        await maintenance.value
        await store.close()
    }
}

/// SDK sessions' open requests for the input route (crow#1623): the pending
/// requests of #1619's projection, the one the status row names first.
struct AgentEventStoreRequestSource: AgentRuntimeRequestSource {
    let store: AgentEventStore

    func pendingRequests(session: UUID) async throws -> [AgentRuntimeRequest] {
        try await store.pendingRequests(session: session)
    }
}
