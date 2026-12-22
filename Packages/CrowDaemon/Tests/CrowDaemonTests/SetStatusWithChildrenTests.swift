import Foundation
import Testing
import CrowCore
import CrowEngine
import CrowGit
import CrowIPC
import CrowPersistence
import CrowProvider
@testable import CrowDaemon

/// `set-status <uuid> archived --with-children` (crow#1831, behind the
/// `threads.children` trial): archiving a parent archives its live children
/// too; without the flag the answer asks about them in a `warning`. Only
/// children `spawn-child` started (they store `notifyParent`) count: a session
/// that only records its parent (`threads.lineage`) is never touched.
/// Archiving a child never touches its parent. A temp dev root and store, no
/// agent.
@Suite("set-status archived --with-children (crow#1831)")
struct SetStatusWithChildrenTests {

    private struct NoShell: ShellRunner {
        func run(args: [String], env: [String: String], cwd: String?) async throws -> String { "" }
    }

    struct Fixture {
        let root: URL
        let router: CommandRouter
        let appState: AppState
        let parent: Session
        let live: [Session]
        let done: Session
        let stranger: Session
        let lineageOnly: Session
    }

    @MainActor
    private func fixture(trial: Bool = true) throws -> Fixture {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("set-status-children-\(UUID().uuidString)")
        try FileManager.default.createDirectory(
            at: root.appendingPathComponent(".claude"), withIntermediateDirectories: true)
        var config = AppConfig()
        if trial { try ExperimentFlags.startTrial(.threadsChildren, now: Date(), in: &config) }
        try ConfigStore.saveConfig(config, devRoot: root.path)

        let parent = Session(name: "parent")
        let live = [
            Session(name: "api-retry-backoff", parentSessionID: parent.id, notifyParent: true),
            Session(name: "infra-terraform", status: .paused, parentSessionID: parent.id, notifyParent: false),
        ]
        let done = Session(name: "done", status: .completed, parentSessionID: parent.id, notifyParent: true)
        let stranger = Session(name: "stranger")
        let lineageOnly = Session(name: "started-by-start-work", parentSessionID: parent.id)
        let sessions = [parent] + live + [done, stranger, lineageOnly]
        let appState = AppState()
        let store = JSONStore(directory: root.appendingPathComponent("store"))
        appState.sessions = sessions
        store.mutate { $0.sessions = sessions }
        let tracker = IssueTracker(
            appState: appState, providerManager: ProviderManager(shellRunner: NoShell()), store: store)
        let router = makeCommandRouter(
            appState: appState, store: store, git: GitManager(), devRoot: root.path, cockpit: nil, tracker: tracker)
        return Fixture(root: root, router: router, appState: appState, parent: parent, live: live, done: done,
                       stranger: stranger, lineageOnly: lineageOnly)
    }

    @MainActor
    private func setStatus(
        _ f: Fixture, _ session: Session, _ status: String, withChildren: JSONValue? = nil
    ) async -> JSONRPCResponse {
        var params: [String: JSONValue] = ["session_id": .string(session.id.uuidString), "status": .string(status)]
        if let withChildren { params["with_children"] = withChildren }
        return await f.router.handle(request: JSONRPCRequest(id: 1, method: "set-status", params: params))
    }

    @MainActor
    private func status(_ f: Fixture, _ session: Session) -> SessionStatus? {
        f.appState.sessions.first { $0.id == session.id }?.status
    }

    @Test @MainActor func withChildrenArchivesTheParentAndItsLiveChildren() async throws {
        let f = try fixture()
        defer { try? FileManager.default.removeItem(at: f.root) }
        let resp = await setStatus(f, f.parent, "archived", withChildren: .bool(true))
        #expect(resp.error == nil)
        #expect(status(f, f.parent) == .archived)
        for child in f.live { #expect(status(f, child) == .archived, "\(child.name)") }
        #expect(status(f, f.done) == .completed, "a finished child keeps its status")
        #expect(status(f, f.stranger) == .active)
        #expect(status(f, f.lineageOnly) == .active, "a session that only records the parent is left alone")
        let rows = try #require(resp.result?["children"]?.arrayValue).compactMap(\.objectValue)
        #expect(Set(rows.compactMap { $0["session_id"]?.stringValue }) == Set(f.live.map(\.id.uuidString)))
        #expect(rows.allSatisfy { $0["status"] == .string("archived") })
        #expect(resp.result?["warning"] == nil)
    }

    @Test @MainActor func withoutTheFlagOnlyTheParentIsArchivedAndTheAnswerAsks() async throws {
        let f = try fixture()
        defer { try? FileManager.default.removeItem(at: f.root) }
        let resp = await setStatus(f, f.parent, "archived")
        #expect(resp.error == nil)
        #expect(status(f, f.parent) == .archived)
        for child in f.live { #expect(status(f, child) != .archived, "\(child.name)") }
        #expect(resp.result?["live_children"] == .int(2))
        let warning = try #require(resp.result?["warning"]?.stringValue)
        #expect(warning.contains("Also archive its 2 children?"), "the lineage-only session isn't counted")
        #expect(!warning.contains("started-by-start-work"))
        #expect(warning.contains("crow set-status --session \(f.parent.id.uuidString) archived --with-children"))
        #expect(resp.result?["children"] == nil)
    }

    @Test @MainActor func archivingAChildNeverTouchesItsParent() async throws {
        let f = try fixture()
        defer { try? FileManager.default.removeItem(at: f.root) }
        let resp = await setStatus(f, f.live[0], "archived", withChildren: .bool(true))
        #expect(resp.error == nil)
        #expect(status(f, f.live[0]) == .archived)
        #expect(status(f, f.parent) == .active)
        #expect(status(f, f.live[1]) == .paused, "nor its sibling")
        #expect(resp.result?["children"] == nil, "it has no children of its own")
    }

    @Test @MainActor func withChildrenIsRefusedBeforeAnythingIsWritten() async throws {
        let f = try fixture()
        defer { try? FileManager.default.removeItem(at: f.root) }
        let paused = await setStatus(f, f.parent, "paused", withChildren: .bool(true))
        #expect(paused.error?.message.contains("with_children goes with archived") == true)
        let malformed = await setStatus(f, f.parent, "archived", withChildren: .string("yes"))
        #expect(malformed.error?.message.contains("with_children must be true or false") == true)
        #expect(status(f, f.parent) == .active)

        let off = try fixture(trial: false)
        defer { try? FileManager.default.removeItem(at: off.root) }
        let refused = await setStatus(off, off.parent, "archived", withChildren: .bool(true))
        #expect(refused.error?.message.contains("crow flag on threads.children") == true)
        #expect(status(off, off.parent) == .active)
        // With the trial off, archiving a parent is as it always was: no question.
        let plain = await setStatus(off, off.parent, "archived")
        #expect(plain.error == nil)
        #expect(plain.result?["warning"] == nil)
        for child in off.live { #expect(status(off, child) != .archived) }
    }
}
