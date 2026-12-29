import CrowCore
import CrowIPC
import CrowPersistence
import Foundation

/// The Inbox cards the operator put away (`inbox-dismiss`), applied to what
/// `list-sessions` hands every client, so a card dismissed on a phone is gone
/// on the desktop too. The rules are in CrowCore's ``InboxDismissal``.
@MainActor
public enum InboxDismissals {
    public typealias Job = (job: JobConfig, streak: JobFailureStreak?)

    /// Every job this machine knows, its own and then the shared ones, each
    /// with its failures in a row.
    public static func jobs(config: AppConfig?, sharedJobs: SharedJobsService?) -> [Job] {
        (config?.jobs ?? []).map { ($0, $0.failing) }
            + (sharedJobs?.definitions ?? []).map { ($0, sharedJobs?.failing($0)) }
    }

    /// The failing ones whose card wasn't dismissed.
    public static func failing(
        _ jobs: [Job], dismissed: [String: InboxDismissal]
    ) -> [(job: JobConfig, streak: JobFailureStreak)] {
        jobs.compactMap { job, streak in
            guard let streak, dismissed[key(job)]?.covers(streak) != true else { return nil }
            return (job, streak)
        }
    }

    /// Drop the dismissals of jobs that aren't in that streak any more, so the
    /// next one shows however long it gets. A job that isn't in `jobs` keeps
    /// its own: the shared ones may not have been read yet.
    public static func forgetRecovered(_ jobs: [Job], store: JSONStore) {
        guard let dismissed = store.data.inboxDismissals, !dismissed.isEmpty else { return }
        let over = jobs.filter { job, streak in
            guard let dismissal = dismissed[key(job)] else { return false }
            return streak.map { !dismissal.covers($0) } ?? true
        }.map { key($0.job) }
        guard !over.isEmpty else { return }
        store.mutate { data in for key in over { data.inboxDismissals?[key] = nil } }
    }

    /// `releases` with `dismissed: true` on each record that can't be read and
    /// whose card was dismissed. The row stays: a release's own card reads it.
    nonisolated public static func releases(_ rows: JSONValue, dismissed: [String: InboxDismissal]) -> JSONValue {
        guard !dismissed.isEmpty, let list = rows.arrayValue else { return rows }
        return .array(list.map { row in
            guard var object = row.objectValue, let id = object["id"]?.stringValue,
                  let why = object["unreadable"]?.stringValue,
                  dismissed[InboxDismissKind.release.key(id)]?.covers([why]) == true else { return row }
            object["dismissed"] = .bool(true)
            return .object(object)
        })
    }

    /// Record the dismissal of one card, over an earlier one of the same card.
    public static func dismiss(_ kind: InboxDismissKind, id: String, ids: [String], store: JSONStore, now: Date = Date()) {
        store.mutate { $0.inboxDismissals = ($0.inboxDismissals ?? [:]).merging(
            [kind.key(id): InboxDismissal(at: now, ids: ids)]) { _, new in new } }
        CrowLog.info("[Inbox] dismissed \(kind.rawValue) \(id)")
    }

    private static func key(_ job: JobConfig) -> String { InboxDismissKind.failingJob.key(job.id.uuidString) }
}
