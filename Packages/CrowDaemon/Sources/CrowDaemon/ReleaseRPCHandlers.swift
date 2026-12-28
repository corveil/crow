import CrowCore
import CrowEngine
import CrowIPC
import CrowPersistence
import Foundation

let releaseURLWebOnlyMessage =
    "Only the operator does this, in Crow's web UI: Settings → Integrations → Releases."
let releaseCardWebOnlyMessage = "Only the operator does this, on the release's card in Crow's web UI."

/// `crow release` (crow#2015, ADR 0046): plan a release, hold it, ask about
/// it, order it after another, follow it (crow#2016), note what its card shows
/// (crow#2017), and keep the repo's recipe. ``ReleaseRPC`` does the work.
///
/// `release-changes` is a read: it fetches `origin` into the clone, and
/// changes nothing Crow keeps.
///
/// Seven are the operator's alone:
///
/// - `release-version-url-allow {repo, url, allowed}`, from Settings →
///   Integrations → Releases.
/// - `release-approve {release, id, shown}`, `release-tag-cancel {release, id}`
///   and `release-stop {release, stopped}`, from the release's card
///   (crow#2018), while the trial `release.approvals` is on. Approving a tag
///   makes ``ReleaseTagger`` push it, and approving a run again or a cancel
///   makes ``ReleaseRunner`` ask GitHub for it (crow#2019).
/// - `release-choose {release, id}` and `release-close {release, reason}`, from
///   the card too (crow#2019): how to go on after a failure, and closing a
///   release without testing it.
/// - `release-later-answer {release, id, answer, note?}`, from the card too
///   (crow#2021): how a check that waited for its date went, when a person has
///   to say so.
///
/// `release-rollback` is the session's: it writes down the commands that would
/// roll a release back, or how that went. `crowd` runs none of them.
///
/// They have no `crow` verb and no MCP tool, and answer only the web UI
/// (``RPCCaller/isWebUI``), a signed-in phone included. That stops a mistake,
/// not a determined agent running as the operator, which could open the
/// WebSocket itself or push a tag with git.
///
/// `release-hold` and `release-clear` are the CLI's and the card's. From the
/// card, the release's session is told.
///
/// Nil `releases`, a test router's: every one answers with an error, so a test
/// never touches the operator's records.
func makeReleaseHandlers(releases: ReleaseRPC?) -> [String: CommandRouter.Handler] {
    @Sendable func service() throws -> ReleaseRPC {
        guard let releases else { throw DaemonRPCError.applicationError("this crowd keeps no release records") }
        return releases
    }
    /// The service, for a request from the web UI.
    @Sendable func fromCard() throws -> ReleaseRPC {
        let releases = try service()
        guard RPCCaller.isWebUI else { throw DaemonRPCError.applicationError(releaseCardWebOnlyMessage) }
        return releases
    }
    let handlers: [String: CommandRouter.Handler] = [
        "release-plan": { params in try await mapRPCError { try await service().plan(params) } },
        "release-changes": { params in try await mapRPCError { try await service().changes(params) } },
        "release-hold": { params in
            try await mapRPCError { try RPCCaller.isWebUI ? service().holdFromCard(params) : service().hold(params) }
        },
        "release-ask": { params in try await mapRPCError { try service().ask(params) } },
        "release-clear": { params in
            try await mapRPCError { try RPCCaller.isWebUI ? service().clearFromCard(params) : service().clear(params) }
        },
        "release-approve": { params in try await mapRPCError { try await fromCard().approve(params) } },
        "release-tag-cancel": { params in try await mapRPCError { try await fromCard().cancelTag(params) } },
        "release-stop": { params in try await mapRPCError { try await fromCard().stop(params) } },
        "release-choose": { params in try await mapRPCError { try await fromCard().choose(params) } },
        "release-close": { params in try await mapRPCError { try await fromCard().close(params) } },
        "release-later-answer": { params in try await mapRPCError { try await fromCard().answerLater(params) } },
        "release-rollback": { params in try await mapRPCError { try await service().rollback(params) } },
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
    /// folders under `devRoot`. Its watcher, its tagger and its runner aren't started, and
    /// ``schedule(_:)`` has the clock of its later checks.
    /// `changed` is called when a record or a recipe was written.
    static func live(devRoot: String, changed: @escaping @Sendable () -> Void = {}) -> ReleaseRPC {
        // One store for all: its lock holds within one instance.
        let store = ReleaseStore(changed: changed)
        let planner = ReleasePlanner(io: .live(workspaceFolders: {
            (ConfigStore.loadConfig(devRoot: devRoot)?.workspaces ?? []).map { "\(devRoot)/\($0.name)" }
        }))
        // A config that can't be read approves nothing.
        let isOn: @Sendable () -> Bool = {
            ConfigStore.loadConfig(devRoot: devRoot).map { ExperimentFlags.isOn(.releaseApprovals, in: $0) } ?? false
        }
        let watcher = ReleaseWatcher(store: store, io: .live(), handsOn: isOn)
        return ReleaseRPC(
            store: store, planner: planner, watcher: watcher,
            tagger: ReleaseTagger(store: store, planner: planner, watcher: watcher, io: .live(), isOn: isOn),
            runner: ReleaseRunner(store: store, watcher: watcher, io: .live(), isOn: isOn),
            approving: isOn)
    }
}
