import CrowCore
import CrowEngine
import CrowIPC
import CrowPersistence
import Foundation

/// `crow release` (crow#2015, ADR 0046): plan a release, hold it, ask about
/// it, order it after another, and keep the repo's recipe. ``ReleaseRPC`` does
/// the work.
///
/// Nothing here tags, approves or deploys, and there is no RPC for it to
/// call. `release-changes` is a read: it fetches `origin` into the clone, and
/// changes nothing Crow keeps.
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
        "release-recipe-set": { params in try await mapRPCError { try service().setRecipe(params) } },
        "release-recipe-get": { params in try await mapRPCError { try service().recipe(params) } },
    ]
    return handlers
}

extension ReleaseRPC {
    /// The operator's records, planned from the clones in the workspaces'
    /// folders under `devRoot`.
    static func live(devRoot: String) -> ReleaseRPC {
        ReleaseRPC(store: ReleaseStore(), planner: ReleasePlanner(io: .live(workspaceFolders: {
            (ConfigStore.loadConfig(devRoot: devRoot)?.workspaces ?? []).map { "\(devRoot)/\($0.name)" }
        })))
    }
}
