import CrowCore
import CrowEngine
import CrowPersistence
import Foundation

/// crowd's handle on the SDK runtime's event store (CROW-1619).
///
/// The store is `agent-runtime.sqlite` beside `store.json`. crowd makes one
/// store at startup and every consumer holds it for the life of the process:
/// the hub and its `authorize`, the runner event sink, restart recovery, the
/// status publisher, scheduled jobs, the input route's request source and
/// the RPC handlers. The file opens at startup when the SDK runtime is on or
/// an earlier run left it. Otherwise the store is deferred: it reads as empty,
/// and the file opens before the first SDK runner starts (crow#1677), so
/// turning the runtime on needs no restart, and a Crow that never turns it on
/// gets no file. The store prunes now and every 10 minutes, and drops the
/// rows of sessions that are gone from `store.json`, unless that file was
/// unreadable and began again empty. crowd closes it before it exits or
/// re-execs, as it does the telemetry database. The runners' events reach it
/// through `StoreAgentRuntimeEventSink`, and the browsers that follow a
/// session read it through `AgentEventHub` (#1620).
final class AgentEventStoreHost: Sendable {
    let store: AgentEventStore
    private let maintenance: Task<Void, Never>

    private init(store: AgentEventStore, maintenance: Task<Void, Never>) {
        self.store = store
        self.maintenance = maintenance
    }

    /// Makes the store for `directory` and starts its pruning. Opens the
    /// file now when the runtime is on or the file exists; a file that won't
    /// open is tried again when a runner starts, which is refused with why.
    static func start(
        directory: URL, sdkRuntimeEnabled: Bool,
        liveSessionIDs: @escaping @Sendable () -> Set<UUID>?,
        log: (String) -> Void
    ) async -> AgentEventStoreHost {
        let store = AgentEventStore.deferred(directory: directory)
        if sdkRuntimeEnabled || FileManager.default.fileExists(atPath: store.path) {
            do {
                try await store.open()
                log("agent event store: \(store.path)")
            } catch {
                log("WARNING: agent event store unavailable at \(store.path) (\(error)); "
                    + "SDK runners won't start until it opens")
            }
        }
        let maintenance = Task.detached {
            await store.runMaintenance(every: .seconds(600)) { liveSessionIDs() }
        }
        return AgentEventStoreHost(store: store, maintenance: maintenance)
    }

    /// Stops the pruning and closes the database.
    func stop() async {
        maintenance.cancel()
        await maintenance.value
        await store.close()
    }
}

/// SDK sessions' open requests for the input route (crow#1623): the pending
/// requests of #1619's projection, the one the status row names first. And
/// their tasks (crow#1695), which a task stop is checked against (crow#1697).
struct AgentEventStoreRequestSource: AgentRuntimeRequestSource {
    let store: AgentEventStore

    func pendingRequests(session: UUID) async throws -> [AgentRuntimeRequest] {
        try await store.pendingRequests(session: session)
    }

    func tasks(session: UUID, includeEnded: Bool) async throws -> [AgentRuntimeTask] {
        try await store.tasks(session: session, includeEnded: includeEnded)
    }
}
