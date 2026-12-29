import CrowCore
import CrowEngine
import CrowIPC
import CrowPersistence
import Foundation

/// `inbox-dismiss` (`crow inbox dismiss`, and **Dismiss** on an Inbox card):
/// put away a card that is no session and has nothing to answer.
///
/// `kind` is `merge_alert`, `failing_job` or `release`, and `id` the repo, the
/// job or the release. It hides what the card says now, on every client; a new
/// alert, a new run of failures or a new reason shows again. `dismissed` is
/// false when there is no such card.
func makeInboxHandlers(
    store: JSONStore, devRoot: String, sharedJobs: SharedJobsService?, mergeNumbers: MergeNumbersService?,
    releases: ReleaseRPC?
) -> [String: CommandRouter.Handler] {
    let handlers: [String: CommandRouter.Handler] = [
        "inbox-dismiss": { params in
            guard let kind = params["kind"]?.stringValue.flatMap(InboxDismissKind.init(rawValue:)) else {
                throw DaemonRPCError.invalidParams(
                    "kind must be one of " + InboxDismissKind.allCases.map(\.rawValue).joined(separator: ", "))
            }
            guard let id = params["id"]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines), !id.isEmpty else {
                throw DaemonRPCError.invalidParams("id required: the repo, the job or the release the card is about")
            }
            let config = kind == .failingJob ? ConfigStore.loadConfig(devRoot: devRoot) : nil
            let rows = kind == .release ? releases?.sessionsJSON().arrayValue ?? [] : []
            let found = await MainActor.run { () -> Bool in
                var ids: [String] = []
                switch kind {
                case .mergeAlert:
                    ids = mergeNumbers?.alertIDs(repo: id) ?? []
                    if ids.isEmpty { return false }
                case .failingJob:
                    guard let job = UUID(uuidString: id),
                          InboxDismissals.jobs(config: config, sharedJobs: sharedJobs)
                              .contains(where: { $0.job.id == job && $0.streak != nil }) else { return false }
                case .release:
                    ids = rows.compactMap(\.objectValue).filter { $0["id"]?.stringValue == id }
                        .compactMap { $0["unreadable"]?.stringValue }
                    if ids.isEmpty { return false }
                }
                InboxDismissals.dismiss(kind, id: id, ids: ids, store: store)
                return true
            }
            return ["kind": .string(kind.rawValue), "id": .string(id), "dismissed": .bool(found)]
        },
    ]
    return handlers
}
