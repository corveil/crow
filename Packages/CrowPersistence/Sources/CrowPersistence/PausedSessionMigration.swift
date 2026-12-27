import CrowCore
import Foundation

/// What becomes of a session an earlier Crow had paused (crow#1987).
///
/// `paused` was a status and a sidebar section of its own. Snooze is now the
/// one way to set a session aside, so a paused session is loaded as active
/// and snoozed with no end time. It wakes when something new needs the
/// operator. Nothing stores `paused` any more, so running this again finds
/// nothing to do, and until the first write after a load every load gives the
/// same result.
enum PausedSessionMigration {
    /// `data` with its paused sessions snoozed. Returns how many there were.
    @discardableResult
    static func apply(to data: inout StoreData) -> Int {
        var moved = 0
        for index in data.sessions.indices where data.sessions[index].status == .paused {
            data.sessions[index].status = .active
            moved += 1
            // One that was snoozed as well keeps its own end time. The primary
            // Manager is never snoozed.
            guard !data.sessions[index].isSnoozed, data.sessions[index].id != AppState.managerSessionID
            else { continue }
            data.sessions[index].snoozedUntil = SessionSnooze.indefiniteUntil
            data.sessions[index].snoozedAt = data.sessions[index].updatedAt
            data.sessions[index].snoozeWakeOn = SnoozePRWake.allCases
        }
        return moved
    }
}
