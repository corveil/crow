import CrowCore
import CrowGit
import CrowIPC
import CrowPersistence
import Foundation
import Testing
@testable import CrowDaemon

/// crow#1912: `get-review-history`, and the Scorecard block its trial flag gates.
@Suite("Review history RPCs (crow#1912)")
@MainActor
struct ReviewHistoryRPCTests {
    private let prURL = "https://github.com/acme/api/pull/88"

    @Test func theCommandAlwaysListsAndTheScorecardOnlyWithTheFlagOn() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("crow-1912-\(UUID().uuidString)")
        try FileManager.default.createDirectory(
            at: dir.appendingPathComponent(".claude"), withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        // No session: the PR's were deleted.
        let store = JSONStore.temporary()
        store.mutate { $0.prRoundHistory = [prURL: PRRoundHistory(reviewRounds: 5)] }
        let router = makeCommandRouter(
            appState: AppState(), store: store, git: GitManager(), devRoot: dir.path, cockpit: nil)
        func call(_ method: String) async -> [String: JSONValue]? {
            await router.handle(request: JSONRPCRequest(id: 1, method: method)).result
        }

        let off = try #require(await call("get-review-history"))
        let row = try #require(off["prs"]?.arrayValue?.first?.objectValue)
        #expect(row["pr_url"]?.stringValue == prURL)
        #expect(row["review_rounds"]?.intValue == 5)
        #expect(row["fix_rounds"] == .null)
        #expect(row["state"] == .null)
        #expect(try #require(await call("get-scorecard"))["reviewHistory"] == nil)

        var config = AppConfig()
        try ExperimentFlags.startTrial(.reviewsHistory, now: Date(), in: &config)
        try ConfigStore.saveConfig(config, devRoot: dir.path)
        #expect(try #require(await call("get-scorecard"))["reviewHistory"]?.objectValue == off)
    }

    @Test func aSessionStillOnThePRAddsItsStateAndLedger() {
        let session = Session(name: "__TEST__ReviewHistory", kind: .work)
        let appState = AppState()
        appState.sessions = [session]
        appState.links[session.id] = [SessionLink(
            sessionID: session.id, label: "PR #88", url: prURL, linkType: .pr,
            reviewRounds: ReviewRoundLedger(started: 3))]
        appState.prStatus[session.id] = PRStatus(isOpen: true)
        let list = reviewHistory(from: appState, stored: StoreData())
        #expect(list.prs.map(\.reviewRounds) == [3])
        #expect(list.prs.map(\.state) == [.open])
    }
}
