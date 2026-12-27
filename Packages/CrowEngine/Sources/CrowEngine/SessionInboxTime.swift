import CrowCore
import CrowIPC
import Foundation

/// `inbox_at` on `list-sessions` (crow#1819): when a session last came back to
/// the operator. The web sidebar sorts Active, In Review and Reviews by it,
/// newest first, so a session that just finished, failed or started waiting on
/// you rises to the top.
///
/// It is the latest of:
/// - the session's creation;
/// - the last prompt it was sent (`UserPromptSubmit`), or for an SDK session
///   the start of its current run;
/// - the end of its latest run: a terminal session's last top-level `Stop` or
///   `StopFailure`, an SDK session's latest run completing;
/// - the request it waits on opening: a terminal session's pending
///   notification, an SDK session's pending approval or question.
///
/// Every input is something crowd already holds. A terminal session's last
/// prompt is in memory only, so after a `crowd` restart it counts from the
/// persisted turn end and attention instead.
@MainActor
public enum SessionInboxTime {

    /// `session`'s inbox time from what `appState` holds for it now.
    public static func inboxAt(for session: Session, appState: AppState) -> Date {
        let hook = appState.existingHookState(for: session.id)
        // An SDK session's runtime status, as crowd last published it. A
        // session that fell back to the terminal has none.
        let runtime = session.agentRuntime == .sdk ? hook?.runtimeStatus : nil
        let parse = RuntimeSessionStatus.parseTimestamp
        return latest(createdAt: session.createdAt, [
            lastTurnAt(for: session, appState: appState),
            hook?.pendingNotification?.timestamp,
            runtime?.attentionSince,
            runtime?.pendingRequest.flatMap { parse($0.createdAt) },
        ])
    }

    /// When the agent last started or ended a turn, whichever is later: the
    /// inputs of `inboxAt` that say it worked. Nil when crowd knows of none.
    public static func lastTurnAt(for session: Session, appState: AppState) -> Date? {
        let hook = appState.existingHookState(for: session.id)
        let runtime = session.agentRuntime == .sdk ? hook?.runtimeStatus : nil
        let parse = RuntimeSessionStatus.parseTimestamp
        return [
            hook?.lastPromptAt,
            runtime?.workingSince.flatMap(parse),
            hook?.lastTopLevelStopAt,
            runtime?.latestRunCompletedAt.flatMap(parse),
        ].compactMap { $0 }.max()
    }

    /// The latest of `createdAt` and every date given.
    public nonisolated static func latest(createdAt: Date, _ dates: [Date?]) -> Date {
        dates.reduce(createdAt) { current, date in
            guard let date, date > current else { return current }
            return date
        }
    }

    /// `inbox_at` as `list-sessions` prints it: ISO-8601 in UTC with
    /// milliseconds, since two sessions can come back in the same second.
    public nonisolated static func field(_ date: Date) -> JSONValue {
        .string(SharedISO8601.fractional.string(from: date))
    }
}
