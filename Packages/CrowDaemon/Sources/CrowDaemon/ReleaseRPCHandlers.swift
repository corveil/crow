import CrowCore
import CrowEngine
import CrowIPC
import CrowPersistence
import Foundation

let releaseURLWebOnlyMessage =
    "Only the operator does this, in Crow's web UI: Settings → Integrations → Releases."

/// `crow release` (crow#2015, ADR 0046): plan a release, hold it, ask about
/// it, order it after another, follow it (crow#2016), note what its card shows
/// (crow#2017), and keep the repo's recipe. ``ReleaseRPC`` does the work.
///
/// Nothing here tags, approves or deploys, and there is no RPC for it to
/// call. `release-changes` is a read: it fetches `origin` into the clone, and
/// changes nothing Crow keeps.
///
/// `release-version-url-allow {repo, url, allowed}` is the operator's, from
/// Settings → Integrations → Releases. It has no `crow` verb and answers only
/// the web UI (``RPCCaller/isWebUI``), a signed-in phone included. That stops a
/// mistake, not a determined agent running as the operator.
///
/// Nil `releases`, a test router's: every one answers with an error, so a test
/// never touches the operator's records.
func makeReleaseHandlers(releases: ReleaseRPC?) -> [String: CommandRouter.Handler] {
    @Sendable func service() throws -> ReleaseRPC {
        guard let releases else { throw DaemonRPCError.applicationError("this crowd keeps no release records") }
        return releases
    }
    let handlers: [String: CommandRouter.Handler] = [
        "release-plan": { params in try await mapRPCError { try await service().plan(params) } },
        "release-changes": { params in try await mapRPCError { try await service().changes(params) } },
        "release-hold": { params in try await mapRPCError { try service().hold(params) } },
        "release-ask": { params in try await mapRPCError { try service().ask(params) } },
        "release-clear": { params in try await mapRPCError { try service().clear(params) } },
        "release-order": { params in try await mapRPCError { try service().order(params) } },
        "release-list": { params in try await mapRPCError { try service().list(params) } },
        "release-get": { params in try await mapRPCError { try service().get(params) } },
        "release-watch": { params in try await mapRPCError { try await service().watch(params) } },
        "release-read-add": { params in try await mapRPCError { try service().addRead(params) } },
        "release-note": { params in try await mapRPCError { try service().note(params) } },
        "release-urls": { params in try await mapRPCError { try service().urls(params) } },
        "release-version-url-allow": { params in
            let releases = try service()
            guard RPCCaller.isWebUI else { throw DaemonRPCError.applicationError(releaseURLWebOnlyMessage) }
            return try await mapRPCError { try await releases.allowURL(params) }
        },
        "release-recipe-set": { params in try await mapRPCError { try service().setRecipe(params) } },
        "release-recipe-get": { params in try await mapRPCError { try service().recipe(params) } },
    ]
    return handlers
}

extension ReleaseRPC {
    /// The operator's records, planned from the clones in the workspaces'
    /// folders under `devRoot`. Its watcher isn't started.
    /// `changed` is called when a record or a recipe was written.
    static func live(devRoot: String, changed: @escaping @Sendable () -> Void = {}) -> ReleaseRPC {
        // One store for both: its lock holds within one instance.
        let store = ReleaseStore(changed: changed)
        return ReleaseRPC(
            store: store,
            planner: ReleasePlanner(io: .live(workspaceFolders: {
                (ConfigStore.loadConfig(devRoot: devRoot)?.workspaces ?? []).map { "\(devRoot)/\($0.name)" }
            })),
            watcher: ReleaseWatcher(store: store, io: .live()))
    }
}
