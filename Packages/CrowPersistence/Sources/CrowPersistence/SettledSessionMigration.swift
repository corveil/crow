import CrowCore
import Foundation

/// What becomes of a session an earlier Crow had settled (crow#1984).
///
/// Settle was a trial (crow#1827) that set an open session aside with a
/// `settledAt` date on its record. It is gone, and ``Session`` no longer
/// decodes the date, so this reads it from the raw `store.json` as the store
/// loads. A session that was idle is snoozed with no end time, which keeps it
/// out of the way as Settle did. One that wasn't idle is left active. The
/// first write after the load drops the old keys, and until then every load
/// gives the same result.
enum SettledSessionMigration {
    /// `data`, decoded from `raw`, with its settled sessions snoozed. Returns
    /// how many it snoozed.
    @discardableResult
    static func apply(to data: inout StoreData, raw: Data) -> Int {
        // Nearly every load: no session was settled, so no second decode.
        guard raw.range(of: Data(#""settledAt""#.utf8)) != nil else { return 0 }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        guard let legacy = try? decoder.decode(LegacyStore.self, from: raw) else { return 0 }
        let settledAt = Dictionary(
            legacy.sessions.compactMap { row in row.id.flatMap { id in row.settledAt.map { (id, $0) } } },
            uniquingKeysWith: { first, _ in first })
        var snoozed = 0
        for index in data.sessions.indices {
            let session = data.sessions[index]
            guard let at = settledAt[session.id], !session.isSnoozed, SessionSnooze.isOpen(session),
                  session.id != AppState.managerSessionID,
                  isIdle(session, hook: data.hookStates?[session.id.uuidString]) else { continue }
            data.sessions[index].snoozedUntil = SessionSnooze.indefiniteUntil
            data.sessions[index].snoozedAt = at
            // Settle ended on any new turn, Crow's prompts about the PR
            // included. A snooze doesn't, so it wakes on the PR's news itself.
            data.sessions[index].snoozeWakeOn = SnoozePRWake.allCases
            snoozed += 1
        }
        return snoozed
    }

    /// Nothing runs, waits on the operator or is queued.
    private static func isIdle(_ session: Session, hook: PersistedHookState?) -> Bool {
        if session.agentQueue?.entries.isEmpty == false { return false }
        guard let hook else { return true }
        return hook.pendingNotification == nil && (hook.activityState == .idle || hook.activityState == .done)
    }

    private struct LegacyStore: Decodable {
        var sessions: [Row]

        struct Row: Decodable {
            var id: UUID?
            var settledAt: Date?

            private enum CodingKeys: String, CodingKey { case id, settledAt }

            init(from decoder: Decoder) throws {
                let container = try decoder.container(keyedBy: CodingKeys.self)
                id = try? container.decode(UUID.self, forKey: .id)
                settledAt = try? container.decode(Date.self, forKey: .settledAt)
            }
        }
    }
}
