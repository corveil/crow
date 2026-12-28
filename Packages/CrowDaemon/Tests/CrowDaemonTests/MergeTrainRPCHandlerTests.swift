import CrowCore
@testable import CrowEngine
import CrowIPC
import CrowPersistence
import Foundation
import Testing
@testable import CrowDaemon

/// `get-merge-train` and `get-merge-train-comparison` (crow#1978). No GitHub: the
/// train's IO is a stub, and nothing here starts its loop.
@Suite("MergeTrain RPC (crow#1978)")
@MainActor
struct MergeTrainRPCHandlerTests {
    func train() -> MergeTrain {
        let appState = AppState()
        let session = Session(name: "s", status: .active, kind: .work)
        appState.sessions = [session]
        appState.links[session.id] = [SessionLink(
            sessionID: session.id, label: "PR #1", url: "https://github.com/acme/api/pull/1", linkType: .pr)]
        appState.worktrees[session.id] = [SessionWorktree(
            sessionID: session.id, repoName: "api", repoPath: "/api", worktreePath: "/api-1", branch: "b1",
            isPrimary: true)]
        let train = MergeTrain(
            appState: appState,
            directory: FileManager.default.temporaryDirectory.appendingPathComponent("train-rpc-\(UUID().uuidString)"),
            io: .init(
                readPR: { _, n in
                    .success(CIQueuePR(
                        number: n, url: "https://github.com/acme/api/pull/\(n)", title: "One", head: "h", headRef: "b1",
                        labels: ["crow:merge"], checksState: "SUCCESS", latestReviewStates: ["APPROVED"],
                        approvedCommitOids: ["h"], reviewsFetched: true))
                },
                labeledOpen: { _ in [] }, behindBy: { _, _, _ in 0 }, requiresUpToDate: { _, _ in true }),
            actuator: nil, enabledProvider: { true })
        train.mergeSettingProvider = { _ in .ship }
        train.mergeGateRulesProvider = { _, _ in .approvedOnly }
        return train
    }

    @Test func theStatusAndTheComparisonNameThePR() async throws {
        let train = train()
        await train.tick()
        let handlers = makeMergeTrainHandlers(train: train, devRoot: NSTemporaryDirectory())
        let status = try await handlers["get-merge-train"]!(["repo": .string("acme/api")])
        #expect(status["enabled"] == .bool(true) && status["shadow"] == .bool(true))
        let car = status["repos"]?.arrayValue?.first?.objectValue?["cars"]?.arrayValue?.first?.objectValue
        #expect(car?["number"] == .int(1) && car?["state"] == .string("merging"))
        #expect(car?["next_step"] == .string("merge"))

        let compared = try await handlers["get-merge-train-comparison"]!(["days": .int(1)])
        let repo = compared["repos"]?.arrayValue?.first?.objectValue
        #expect(repo?["planned"]?.objectValue?["merges"] == .int(1))
        #expect(repo?["prs"]?.arrayValue?.first?.objectValue?["outcome"] == .string("open"))
    }

    @Test func aBadDayCountIsRefusedAndNoTrainIsOff() async throws {
        let handlers = makeMergeTrainHandlers(train: nil, devRoot: NSTemporaryDirectory())
        #expect(try await handlers["get-merge-train"]!([:])["enabled"] == .bool(false))
        #expect(try await handlers["get-merge-train-comparison"]!([:])["repos"] == .array([]))
        for bad in [JSONValue.int(0), .int(15), .string("x")] {
            await #expect(throws: (any Error).self) { try await handlers["get-merge-train-comparison"]!(["days": bad]) }
        }
    }

    /// `merge-train-set` writes config.json, which the train reads on every
    /// pass and before every write, so no restart (crow#1983).
    @Test func setTurnsOneRepoOnAndOff() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("train-set-\(UUID().uuidString)").path
        try FileManager.default.createDirectory(atPath: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(atPath: root) }
        let set = makeMergeTrainHandlers(train: nil, devRoot: root)["merge-train-set"]!
        func acting() -> [String] { ConfigStore.loadConfig(devRoot: root)?.mergeTrain.actingRepos ?? [] }

        let answer = try await set(["repo": .string("Acme/API"), "acting": .bool(true)])
        #expect(answer["merge_train"]?.objectValue?["acting_repos"] == .array([.string("acme/api")]))
        #expect(answer["restart_required"] == .bool(false))
        _ = try await set(["repo": .string("o/r"), "acting": .bool(true)])
        #expect(acting() == ["acme/api", "o/r"])
        _ = try await set(["repo": .string("acme/api"), "acting": .bool(false)])
        #expect(acting() == ["o/r"], "the other repo keeps its own")

        for bad: [String: JSONValue] in [
            [:], ["repo": .string("o/r")], ["acting": .bool(false)], ["repo": .string("o"), "acting": .bool(false)],
            ["repo": .string("--x/y z"), "acting": .bool(false)], ["repo": .string("o/r"), "acting": .string("no")],
        ] {
            await #expect(throws: (any Error).self) { try await set(bad) }
        }
        #expect(acting() == ["o/r"], "a refused call changes nothing")
    }
}
