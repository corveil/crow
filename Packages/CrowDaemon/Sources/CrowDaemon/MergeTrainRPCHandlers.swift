import CrowCore
import CrowEngine
import CrowIPC
import CrowPersistence
import Foundation

/// The merge train's verbs (crow#1978, crow#1983, ADR 0047): `get-merge-train`
/// (`crow merge-train status`, and the web's Merge train page),
/// `get-merge-train-comparison` (`crow merge-train compare`), which both read what
/// crowd last planned, and `merge-train-set` (`crow merge-train set`), which says
/// whether the train acts in one repo or only plans there.
///
/// `merge-train-set` isn't gated in `RPCWebSocketHandler.localOnlyDenial`, as
/// `ci-queue-set` isn't: no secrets, and the page's button must work from a
/// phone. The train merges only what the merge gate passes.
func makeMergeTrainHandlers(train: MergeTrain?, devRoot: String) -> [String: CommandRouter.Handler] {
    let handlers: [String: CommandRouter.Handler] = [
        "get-merge-train": { params in
            let repo = params["repo"]?.stringValue
            return await MainActor.run { train?.statusJSON(repo: repo).objectValue } ?? off
        },
        "get-merge-train-comparison": { params in
            let repo = params["repo"]?.stringValue
            var days = 7
            if let given = params["days"], given != .null {
                let most = Int(MergeTrainLog.keptFor / 86_400)
                guard let value = given.intValue, (1...most).contains(value) else {
                    throw RPCError.invalidParams("days must be 1 to \(most)")
                }
                days = value
            }
            return await MainActor.run { train?.comparisonJSON(repo: repo, days: days).objectValue } ?? off
        },
        "merge-train-set": { params in
            try await mapRPCError {
                guard let repo = params["repo"]?.stringValue, CIQueueControlsStore.isRepoSlug(repo) else {
                    throw RPCError.invalidParams("repo is required, as owner/name")
                }
                guard let acting = try SettingsRPC.patchBool(params, "acting") else {
                    throw RPCError.invalidParams("acting is required: true to act, false to only plan")
                }
                try mutateConfig(devRoot: devRoot) { $0.mergeTrain.setActs(acting, in: repo) }
                CrowLog.automation("merge-train: set \(repo.lowercased()) to \(acting ? "act" : "only plan")")
                // Act on the change now rather than at the next pass.
                if let train { Task { await train.tick() } }
                let repos = ConfigStore.loadConfig(devRoot: devRoot)?.mergeTrain.actingRepos ?? []
                return [
                    "merge_train": .object([
                        "repo": .string(repo.lowercased()), "acting": .bool(acting),
                        "acting_repos": .array(repos.map { .string($0) }),
                    ]),
                    "restart_required": .bool(false),
                ]
            }
        },
    ]
    return handlers
}

/// No train (a test router).
private let off: [String: JSONValue] = [
    "enabled": .bool(false), "shadow": .bool(true), "acting_repos": .array([]), "repos": .array([]),
]
