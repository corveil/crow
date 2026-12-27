import Foundation
import Testing
import CrowCore
import CrowPersistence
@testable import CrowEngine

/// Deleting a session in the middle of a family keeps the rest of it together
/// for the sidebar (crow#2032), through the real `deleteSession`, which the
/// operator's Delete and the automatic cleanup both run.
@Suite("Session families after a delete (crow#2032)")
@MainActor
struct SessionFamilyAfterDeleteTests {
    /// A (open) started B1, B1 started B2 (both finished), B2 started Manager C,
    /// and C started D.
    @MainActor struct Family {
        let directory: URL
        let appState = AppState()
        let store: JSONStore
        let service: SessionService
        let a, b1, b2, c, d: Session

        init() {
            directory = URL(fileURLWithPath: NSTemporaryDirectory())
                .appendingPathComponent("crow-2032-\(UUID().uuidString)")
            store = JSONStore(directory: directory)
            let long = Date(timeIntervalSinceNow: -7200)
            a = Session(name: "A")
            b1 = Session(name: "B1", status: .completed, updatedAt: long, parentSessionID: a.id, notifyParent: true)
            b2 = Session(name: "B2", status: .completed, updatedAt: long, parentSessionID: b1.id)
            c = Session(name: "C", kind: .manager, parentSessionID: b2.id)
            d = Session(name: "D", parentSessionID: c.id, notifyParent: true)
            let all = [a, b1, b2, c, d]
            appState.sessions = all
            store.mutate { $0.sessions = all }
            service = SessionService(store: store, appState: appState, hostBridge: NoopHostBridge())
        }
    }

    @Test("C goes on from A, in memory, in the store and after a restart", arguments: [false, true])
    func theFamilyHolds(lowestFirst: Bool) async throws {
        let f = Family()
        defer { try? FileManager.default.removeItem(at: f.directory) }
        for session in lowestFirst ? [f.b2, f.b1] : [f.b1, f.b2] { await f.service.deleteSession(id: session.id) }

        for sessions in [f.appState.sessions, f.store.data.sessions, JSONStore(directory: f.directory).data.sessions] {
            #expect(sessions.map(\.name) == ["A", "C", "D"])
            let c = try #require(sessions.first { $0.id == f.c.id })
            #expect(c.nestingParentID == f.a.id)
            #expect(c.parentSessionID == f.b2.id)
            #expect(sessions.first { $0.id == f.d.id }?.nestingParentID == f.c.id)
        }
    }

    @Test("two deletes at once keep it too")
    func deletesAtOnce() async {
        let f = Family()
        defer { try? FileManager.default.removeItem(at: f.directory) }
        async let first: Void = f.service.deleteSession(id: f.b1.id)
        async let second: Void = f.service.deleteSession(id: f.b2.id)
        _ = await (first, second)
        #expect(f.appState.sessions.first { $0.id == f.c.id }?.nestingParentID == f.a.id)
    }

    @Test("with A deleted too, nothing is left above C")
    func theTopGoes() async {
        let f = Family()
        defer { try? FileManager.default.removeItem(at: f.directory) }
        for session in [f.b2, f.b1, f.a] { await f.service.deleteSession(id: session.id) }
        #expect(f.appState.sessions.map(\.familyParentID) == [nil, nil])
    }

    /// The grandparent doesn't become the parent of anything it didn't start.
    @Test("notices, the spawn cap, Waiting on N and the hold stay with the parent")
    func onlyTheSidebarFollows() async throws {
        let f = Family()
        defer { try? FileManager.default.removeItem(at: f.directory) }
        // A child B1 spawned, still running when B1 is deleted.
        let e = Session(name: "E", parentSessionID: f.b1.id, notifyParent: true)
        f.appState.sessions.append(e)
        for session in [f.b2, f.b1] { await f.service.deleteSession(id: session.id) }

        let sessions = f.appState.sessions
        #expect(sessions.first { $0.id == e.id }?.nestingParentID == f.a.id)
        #expect(SessionChildren.byParent(sessions)[f.a.id] == nil)
        #expect(SessionChildren.liveCount(of: f.a.id, in: sessions) == 0)
        #expect(ChildSpawn.spawnedLiveChildren(of: f.a.id, in: sessions).isEmpty)
        #expect(!SessionChildren.holdsParent(try #require(sessions.first { $0.id == f.c.id })))
    }
}
