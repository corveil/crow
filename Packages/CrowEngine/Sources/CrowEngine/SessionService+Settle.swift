import CrowCore
import CrowPersistence
import Foundation

// Settle, unsettle and the auto-settle opt-out (crow#1827). Each writes the
// session in AppState and through the one injected `JSONStore` (#728). None
// touches `updatedAt`: settling is attention, not activity, and must not move
// the retention clock of a session that completes later.

extension SessionService {

    /// Settle the session at `at`: it leaves the sidebar's open sections for
    /// Settled, and its SDK runner is parked once nothing holds it. `why` is
    /// for the log. Returns false when the session doesn't exist or is
    /// settled already (its `settledAt` stands).
    @discardableResult
    public func settleSession(id: UUID, at: Date = Date(), why: String) -> Bool {
        guard let idx = appState.sessions.firstIndex(where: { $0.id == id }),
              appState.sessions[idx].settledAt == nil else { return false }
        appState.sessions[idx].settledAt = at
        store.mutate { data in
            if let i = data.sessions.firstIndex(where: { $0.id == id }) { data.sessions[i].settledAt = at }
        }
        CrowLog.info("[Settle] session \(id.uuidString) settled (\(why))")
        return true
    }

    /// Bring the session back from settled at `at`: `settledAt` clears and
    /// `unsettledAt` records when, so auto-settle counts its 7 idle days from
    /// now. `why` is for the log. Returns false when it wasn't settled, so a
    /// caller on a hot path (every hook, every committed batch) writes
    /// nothing for the many sessions that aren't.
    @discardableResult
    public func unsettleSession(id: UUID, at: Date = Date(), why: String) -> Bool {
        guard let idx = appState.sessions.firstIndex(where: { $0.id == id }),
              appState.sessions[idx].settledAt != nil else { return false }
        appState.sessions[idx].settledAt = nil
        appState.sessions[idx].unsettledAt = at
        store.mutate { data in
            if let i = data.sessions.firstIndex(where: { $0.id == id }) {
                data.sessions[i].settledAt = nil
                data.sessions[i].unsettledAt = at
            }
        }
        CrowLog.info("[Settle] session \(id.uuidString) unsettled (\(why))")
        return true
    }

    /// Let auto-settle act on the session (`enabled`), or keep it off it.
    /// Settling it by hand works either way.
    public func setAutoSettle(id: UUID, enabled: Bool) {
        guard let idx = appState.sessions.firstIndex(where: { $0.id == id }),
              appState.sessions[idx].autoSettleDisabled == enabled else { return }
        appState.sessions[idx].autoSettleDisabled = !enabled
        store.mutate { data in
            if let i = data.sessions.firstIndex(where: { $0.id == id }) {
                data.sessions[i].autoSettleDisabled = !enabled
            }
        }
    }

    /// An SDK session's committed batch: a turn that starts, or a request
    /// that opens pending, brings a settled session back. Returns whether it
    /// unsettled it.
    @discardableResult
    public func unsettleOnRuntimeEvents(sessionID: UUID, events: [AgentRuntimeEvent]) -> Bool {
        guard appState.sessions.contains(where: { $0.id == sessionID && $0.settledAt != nil }) else {
            return false
        }
        for event in events {
            switch event.body {
            case .turnStarted:
                return unsettleSession(id: sessionID, why: "a new turn started")
            case .requestOpened(let request) where request.status == .pending:
                return unsettleSession(id: sessionID, why: "an approval or question opened")
            default:
                continue
            }
        }
        return false
    }
}

extension SessionSettlement {
    /// Feed every committed batch that starts a turn or opens a request to
    /// `service`, which brings a settled session back. Runs for crowd's life.
    public nonisolated static func follow(_ store: AgentEventStore, service: SessionService) async {
        for await batch in await store.committedBatches() {
            let events = batch.events.map(\.event).filter {
                switch $0.body {
                case .turnStarted, .requestOpened: true
                default: false
                }
            }
            guard !events.isEmpty else { continue }
            await service.unsettleOnRuntimeEvents(sessionID: batch.sessionID, events: events)
        }
    }
}
