import CrowCore
import CrowEngine
import CrowIPC
import Foundation
import Testing
@testable import CrowDaemon

/// `get-merge-numbers` (crow#1982). No GitHub: the service's IO is a stub, and
/// nothing here starts its loop. Repo and evals are invented.
@Suite("Merge numbers RPC (crow#1982)")
@MainActor
struct MergeNumbersRPCHandlerTests {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent("merge-rpc-\(UUID().uuidString)")

    func service() -> MergeNumbersService {
        let appState = AppState()
        let session = Session(name: "s", status: .active, kind: .work)
        appState.sessions = [session]
        appState.links[session.id] = [SessionLink(
            sessionID: session.id, label: "PR #1", url: "https://github.com/acme/api/pull/1", linkType: .pr)]
        return MergeNumbersService(
            appState: appState, url: root.appendingPathComponent("merge-numbers.json"),
            io: .init(prs: { _, _, _ in [] }, runs: { _, _, _, _ in [] }, gatedWorkflows: { _ in [] }),
            configProvider: { nil })
    }

    func write(_ text: String, _ path: String) throws {
        let url = root.appendingPathComponent(path)
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(text.utf8).write(to: url)
    }

    func call(
        _ service: MergeNumbersService?, _ params: [String: JSONValue] = [:]
    ) async throws -> [String: JSONValue] {
        let evals = EvalResults(folders: [.simulator: root.appendingPathComponent("sim")])
        let handlers = makeMergeNumbersHandlers(service: service, evals: EvalResultsReader(evals))
        return try await handlers["get-merge-numbers"]!(params)
    }

    @Test func aRepoNotReadYetIsListedWithNothingKnown() async throws {
        let result = try await call(service())
        let repos = result["pipeline"]?.objectValue?["repos"]?.arrayValue
        #expect(repos?.count == 1)
        #expect(repos?.first?.objectValue?["repo"] == .string("acme/api"))
        #expect(repos?.first?.objectValue?["read_at"] == .null)
        #expect(repos?.first?.objectValue?["recent"] == .null)
        #expect(result["pipeline"]?.objectValue?["targets"]?.objectValue?["suites_per_merged_pr"] == .double(1.5))
        #expect(try await call(service(), ["repo": .string("x/y")])["pipeline"]?.objectValue?["repos"] == .array([]))
    }

    @Test func everySuiteIsListedRunOrNot() async throws {
        try write(#"{"at":"2026-03-10T09:00:00Z","commit":"abc1234","uncommitted":false}"#, "sim/r1/meta.json")
        try write(#"{"cases":[{"name":"a","passed":true},{"name":"b","passed":false}]}"#, "sim/r1/result.json")
        let evals = try await call(nil)["evals"]?.arrayValue?.compactMap(\.objectValue) ?? []
        #expect(evals.map { $0["suite"] } == [.string("merge-simulator"), .string("field"), .string("skills")])
        let last = evals[0]["last"]?.objectValue
        #expect(last?["commit"] == .string("abc1234"))
        #expect(last?["model"] == .null)
        #expect(last?["passed"] == .int(1))
        #expect(last?["total"] == .int(2))
        #expect(evals[1]["last"] == .null)
        #expect(evals[1]["command"] == .string("evals/field/run.py run"))
    }

    @Test func theResultFilesAreReadEveryHalfMinuteAtMost() async throws {
        final class Clock: @unchecked Sendable { var now = Date(timeIntervalSince1970: 1_000) }
        let clock = Clock()
        let reader = EvalResultsReader(
            EvalResults(folders: [.simulator: root.appendingPathComponent("sim")]), now: { clock.now })
        #expect(await reader.reports()[0].last == nil)
        try write(#"{"at":"2026-03-10T09:00:00Z"}"#, "sim/r1/meta.json")
        try write(#"{"cases":[{"name":"a","passed":true}]}"#, "sim/r1/result.json")
        #expect(await reader.reports()[0].last == nil)
        clock.now += 31
        #expect(await reader.reports()[0].last?.passed == 1)
    }
}
