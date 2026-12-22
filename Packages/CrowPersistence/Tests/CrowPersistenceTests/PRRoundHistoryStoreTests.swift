import Foundation
import Testing
import CrowCore
@testable import CrowPersistence

@Suite("PR round history in store.json (crow#1911)")
struct PRRoundHistoryStoreTests {
    private let prURL = "https://github.com/acme/app/pull/9"

    @Test func aStoreFromBeforeItReadsAsUnknown() throws {
        let dir = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("crow-1911-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        try Data("""
            {"sessions":[],"worktrees":[],"links":[],"terminals":[],
             "reviewRounds":{"\(prURL)":{"started":4,"updatedAt":"2026-12-01T00:00:00Z"}}}
            """.utf8).write(to: dir.appendingPathComponent("store.json"))
        let store = JSONStore(directory: dir)
        #expect(store.data.reviewRounds?[prURL]?.started == 4)
        #expect(store.data.prRoundHistory == nil)

        store.mutate { $0.prRoundHistory = [prURL: PRRoundHistory(fixVerdicts: ["self-review@abc"], workTurns: ["s": 3])] }
        let reloaded = JSONStore(directory: dir)
        #expect(reloaded.data.prRoundHistory?[prURL]?.fixRounds == 1)
        #expect(reloaded.data.prRoundHistory?[prURL]?.reviewTurns == nil)
        #expect(reloaded.data.reviewRounds?[prURL]?.started == 4)
    }
}
