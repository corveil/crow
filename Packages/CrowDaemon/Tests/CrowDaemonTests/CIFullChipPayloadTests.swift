import CrowCore
import CrowEngine
import CrowIPC
import CrowPersistence
import Foundation
import Testing
@testable import CrowDaemon

/// `ci_full` on `list-sessions-live` (crow#2007): the CI chip's facts, behind
/// the `ci.fullChip` trial flag. CrowEngine's `CIFullChipTests` cover what is
/// in it; these cover the wire.
@Suite("ci_full on list-sessions-live (crow#2007)")
@MainActor
struct CIFullChipPayloadTests {
    let appState = AppState()

    /// A session per PR of `o/r`, each on branch b<n>.
    func add(_ n: Int, repo: String = "o/r", _ status: PRStatus) -> UUID {
        let s = Session(name: "r-\(n)", status: .active, kind: .work)
        appState.sessions.append(s)
        appState.links[s.id] = [SessionLink(
            sessionID: s.id, label: "PR #\(n)", url: "https://github.com/\(repo)/pull/\(n)", linkType: .pr)]
        appState.prStatus[s.id] = status
        return s.id
    }

    func config(flag: Bool = true) -> AppConfig {
        var config = AppConfig()
        config.experiments[ExperimentSpec.ciFullChip.key] = ExperimentState(enabled: flag)
        return config
    }

    func row(_ id: UUID, _ config: AppConfig?) -> [String: JSONValue]? {
        encodeLiveSessions(snapshotLiveSessions(
            from: appState, ciFull: CIFullChipSource(appState: appState, config: config, queue: nil)
        ))["sessions"]?.objectValue?[id.uuidString]?.objectValue
    }

    let waiting = PRStatus(checksPass: .unknown, usesCIGate: true, awaitsFullSuite: true)

    @Test func ciFullIsASiblingOfPR() {
        let id = add(1, waiting)
        #expect(row(id, config())?["ci_full"]?.objectValue?["awaits_label"] == .bool(true))
        #expect(row(id, config(flag: false))?["ci_full"] == nil)
        // `pr`, which `get-pr-status` shares, never grows a key.
        #expect(row(id, config())?["pr"] == row(id, nil)?["pr"])
    }

    /// The web offers Merge PR for a PR that waits for its suite only where
    /// the merge train acts (crow#1983).
    @Test func aPRInARepoTheTrainActsInSaysSo() {
        let on = add(1, repo: "O/R", waiting)
        let off = add(2, repo: "o/other", waiting)
        let rows = encodeLiveSessions(snapshotLiveSessions(from: appState, trainRepos: ["o/r"]))["sessions"]?.objectValue
        #expect(rows?[on.uuidString]?.objectValue?["on_merge_train"] == .bool(true))
        #expect(rows?[off.uuidString]?.objectValue?["on_merge_train"] == nil)
    }

    @Test func theRPCReadsTheFlagOnEachCall() async throws {
        let id = add(1, waiting)
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("ci-full-\(UUID().uuidString)").path
        let handlers = makeSnapshotHandlers(
            appState: appState, store: JSONStore.temporary(), rebuildScorecard: nil, devRoot: root)
        func has() async throws -> Bool {
            try await handlers["list-sessions-live"]!([:])["sessions"]?.objectValue?[id.uuidString]?
                .objectValue?["ci_full"] != nil
        }
        #expect(try await has() == false)
        try ConfigStore.saveConfig(config(), devRoot: root)
        #expect(try await has())
        try ConfigStore.saveConfig(config(flag: false), devRoot: root)
        #expect(try await has() == false)
    }
}
