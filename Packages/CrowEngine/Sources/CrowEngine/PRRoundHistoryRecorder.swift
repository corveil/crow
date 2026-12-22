import Foundation
import CrowCore
import CrowPersistence

/// Writes each PR's ``PRRoundHistory`` (crow#1911): the fix rounds, as
/// auto-respond and the quick action hand the work session a prompt, and each
/// side's agent turns, from the SDK event store. Review rounds are written with
/// the round budget's ledger (`ReviewSessionController.updateReviewRounds`).
/// Always on: debug mode only decides whether a row shows the counts.
@MainActor
public final class PRRoundHistoryRecorder {
    private let appState: AppState
    private let store: JSONStore
    /// crowd's SDK event store, set once crowd has opened it. Nil in tests
    /// that don't count turns.
    public var events: AgentEventStore?

    public init(appState: AppState, store: JSONStore) {
        self.appState = appState
        self.store = store
    }

    /// Count `verdict` on `prURL` as one fix round, unless it was counted.
    public func recordFix(prURL: String, verdict: PRFixVerdict) {
        guard store.data.prRoundHistory?[prURL]?.fixVerdicts?.contains(verdict.id) != true else { return }
        store.mutate { $0.prRoundHistory = Self.updating($0.prRoundHistory, prURL) { $0.noteFix(verdict) } }
        CrowLog.automation("[PRRounds] \(prURL) fix round \(store.data.prRoundHistory?[prURL]?.fixRounds ?? 0) (\(verdict.id))")
    }

    /// Store the turns of `sessionID` under the PR it links, or of every
    /// session with nil. A session with no `.pr` link yet is picked up by a
    /// later call: the event store holds its whole count.
    public func recordTurns(sessionID: UUID? = nil) async {
        guard let events, let counts = try? await events.turnCounts(session: sessionID) else { return }
        var changes: [(url: String, id: UUID, side: PRRoundHistory.Side, turns: Int)] = []
        let history = store.data.prRoundHistory ?? [:]
        for (id, turns) in counts {
            guard let session = appState.sessions.first(where: { $0.id == id }),
                  let side = PRRoundHistory.Side(kind: session.kind),
                  let url = appState.links(for: id).first(where: { $0.linkType == .pr })?.url else { continue }
            var entry = history[url] ?? PRRoundHistory()
            if entry.noteTurns(turns, sessionID: id, side: side) { changes.append((url, id, side, turns)) }
        }
        // `store.json` is rewritten whole on every mutate, so only for a change.
        guard !changes.isEmpty else { return }
        store.mutate { data in
            for change in changes {
                data.prRoundHistory = Self.updating(data.prRoundHistory, change.url) {
                    $0.noteTurns(change.turns, sessionID: change.id, side: change.side)
                }
            }
        }
    }

    private nonisolated static func updating(
        _ all: [String: PRRoundHistory]?, _ prURL: String, _ change: (inout PRRoundHistory) -> Void
    ) -> [String: PRRoundHistory] {
        var all = all ?? [:]
        change(&all[prURL, default: PRRoundHistory()])
        return all
    }

    /// Record every session's turns now, then a session's each time one of its
    /// turns starts or ends. Runs for crowd's life.
    public nonisolated static func follow(_ store: AgentEventStore, recorder: PRRoundHistoryRecorder) async {
        let batches = await store.committedBatches()
        await recorder.recordTurns()
        for await batch in batches {
            let hasTurn = batch.events.contains {
                switch $0.event.body {
                case .turnStarted, .turnCompleted: true
                default: false
                }
            }
            if hasTurn { await recorder.recordTurns(sessionID: batch.sessionID) }
        }
    }
}
