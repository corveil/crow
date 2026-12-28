import Foundation
import Testing
import CrowCore
import CrowGit
import CrowIPC
import CrowPersistence
@testable import CrowDaemon

/// crow#1830: a parent's `list-sessions` row carries `children` (oldest first:
/// id, name, status, pill, pr), and `crow set-status <id> completed` says how
/// many children are still live.
@Suite struct ListSessionsChildrenTests {
    @MainActor
    private func router(_ appState: AppState, devRoot: String) -> CommandRouter {
        makeCommandRouter(
            appState: appState,
            store: JSONStore.temporary(),
            git: GitManager(),
            devRoot: devRoot,
            cockpit: nil)
    }

    private func tempDevRoot() throws -> String {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("crow-children-\(UUID().uuidString)")
        try FileManager.default.createDirectory(
            at: dir.appendingPathComponent(".claude"), withIntermediateDirectories: true)
        return dir.path
    }

    private func call(_ router: CommandRouter, _ method: String, _ params: [String: JSONValue]? = nil)
        async throws -> [String: JSONValue] {
        let response = await router.handle(request: JSONRPCRequest(id: 1, method: method, params: params))
        #expect(response.error == nil)
        return try #require(response.result)
    }

    private func rows(_ result: [String: JSONValue]) -> [String: [String: JSONValue]] {
        var out: [String: [String: JSONValue]] = [:]
        for row in result["sessions"]?.arrayValue ?? [] {
            if let object = row.objectValue, let id = object["id"]?.stringValue { out[id] = object }
        }
        return out
    }

    /// A parent with its own PR, a child with a PR whose run is going, a
    /// completed child with none, and a session with no children.
    @MainActor
    private func family() -> (AppState, parent: Session, withPR: Session, done: Session, loner: Session) {
        let t0 = Date(timeIntervalSince1970: 1_797_000_000)
        let appState = AppState()
        let parent = Session(name: "parent", kind: .work, agentRuntime: .sdk, createdAt: t0)
        let withPR = Session(name: "child-pr", kind: .work, agentRuntime: .sdk,
                             createdAt: t0.addingTimeInterval(10), parentSessionID: parent.id)
        let done = Session(name: "child-done", status: .completed, kind: .work,
                           createdAt: t0.addingTimeInterval(5), parentSessionID: parent.id)
        let loner = Session(name: "loner", kind: .work, createdAt: t0)
        appState.sessions = [parent, withPR, done, loner]
        appState.links[parent.id] = [SessionLink(
            sessionID: parent.id, label: "PR #10", url: "https://github.com/o/r/pull/10", linkType: .pr)]
        appState.links[withPR.id] = [SessionLink(
            sessionID: withPR.id, label: "PR #12", url: "https://github.com/o/r/pull/12", linkType: .pr)]
        appState.prStatus[withPR.id] = PRStatus(checksPass: .failing, reviewStatus: .reviewRequired)
        // As crowd's publisher leaves an SDK session that is running a turn.
        appState.hookState(for: withPR.id).runtimeStatus = RuntimeSessionStatus(
            runner: .live, activity: .working, agentState: .working)
        appState.hookState(for: withPR.id).activityState = .working
        return (appState, parent, withPR, done, loner)
    }

    @Test @MainActor func aParentListsItsChildrenOldestFirst() async throws {
        let (appState, parent, withPR, done, loner) = family()
        let listed = rows(try await call(router(appState, devRoot: try tempDevRoot()), "list-sessions"))

        let children = try #require(listed[parent.id.uuidString]?["children"]?.arrayValue).compactMap(\.objectValue)
        #expect(children.map { $0["id"]?.stringValue } == [done.id.uuidString, withPR.id.uuidString])
        #expect(children.map { $0["name"]?.stringValue } == ["child-done", "child-pr"])
        #expect(children.map { $0["status"]?.stringValue } == ["completed", "active"])

        // The completed child: no pill, no PR.
        #expect(children[0]["pill"] == .null)
        #expect(children[0]["pr"] == .null)
        // The working child: its pill and its PR as its own badge reads it.
        #expect(children[1]["pill"] == .string("working"))
        let pr = try #require(children[1]["pr"]?.objectValue)
        #expect(pr["label"] == .string("PR #12"))
        #expect(pr["url"] == .string("https://github.com/o/r/pull/12"))
        #expect(pr["state"] == .string("open"))
        #expect(pr["checks"] == .string("failing"))
        #expect(pr["review"] == .string("reviewRequired"))
        #expect(pr["has_blockers"] == .bool(true))

        // Every listed child's own row names the parent.
        for child in children {
            let id = try #require(child["id"]?.stringValue)
            #expect(listed[id]?["parent_session_id"] == .string(parent.id.uuidString))
        }
        // A session with no children has no key.
        #expect(listed[withPR.id.uuidString]?["children"] == nil)
        #expect(listed[loner.id.uuidString]?["children"] == nil)
    }

    /// crow#2032: what the sidebar nests by once a parent is deleted.
    @Test @MainActor func aRowNamesTheNextSessionUpOnceItsParentIsDeleted() async throws {
        let (appState, parent, withPR, _, _) = family()
        let handedOff = Session(name: "Manager 2", kind: .manager, parentSessionID: withPR.id)
        appState.sessions.append(handedOff)
        let router = router(appState, devRoot: try tempDevRoot())
        var row = try #require(rows(try await call(router, "list-sessions"))[handedOff.id.uuidString])
        #expect(row["family_parent_id"] == .null)

        SessionLineage.remove(withPR.id, from: &appState.sessions)
        let listed = rows(try await call(router, "list-sessions"))
        row = try #require(listed[handedOff.id.uuidString])
        #expect(row["family_parent_id"] == .string(parent.id.uuidString))
        #expect(row["parent_session_id"] == .string(withPR.id.uuidString), "who started it stays")
        // It is no child of the grandparent's: no chip, no hold, no count.
        let children = try #require(listed[parent.id.uuidString]?["children"]?.arrayValue)
        #expect(!children.contains { $0.objectValue?["id"] == .string(handedOff.id.uuidString) })
    }

    @Test @MainActor func completingAParentByHandSaysHowManyChildrenAreLive() async throws {
        let (appState, parent, _, _, loner) = family()
        let router = router(appState, devRoot: try tempDevRoot())
        let result = try await call(router, "set-status", [
            "session_id": .string(parent.id.uuidString), "status": .string("completed"),
        ])
        #expect(result["status"] == .string("completed"))
        #expect(result["live_children"] == .int(1))
        #expect(appState.sessions.first { $0.id == parent.id }?.status == .completed, "it still completes")

        let none = try await call(router, "set-status", [
            "session_id": .string(loner.id.uuidString), "status": .string("completed"),
        ])
        #expect(none["live_children"] == .int(0))

        let paused = try await call(router, "set-status", [
            "session_id": .string(loner.id.uuidString), "status": .string("paused"),
        ])
        #expect(paused["live_children"] == nil, "only a completion says it")
    }
}
