import Foundation
import Testing
import CrowCore
import CrowGit
import CrowIPC
import CrowPersistence
@testable import CrowDaemon

/// CROW-1218 — the first worktree of a session is primary even without the flag.
@Suite struct AddWorktreePrimaryTests {
    @MainActor
    private func router(appState: AppState, store: JSONStore, devRoot: String) -> CommandRouter {
        makeCommandRouter(
            appState: appState, store: store, git: GitManager(),
            devRoot: devRoot, cockpit: nil)
    }

    /// `add-worktree` only accepts `{devRoot}/{workspace}/{dir}` (CROW-1396),
    /// so the fixture's worktrees live under a configured `corveil` workspace.
    private func configureWorkspace(devRoot: String) throws {
        var config = AppConfig()
        config.workspaces = [WorkspaceInfo(name: "corveil")]
        try ConfigStore.saveConfig(config, devRoot: devRoot)
    }

    private func materialize(_ path: String) throws {
        try FileManager.default.createDirectory(atPath: path, withIntermediateDirectories: true)
        try "gitdir: /dev/null".write(
            toFile: (path as NSString).appendingPathComponent(".git"),
            atomically: true, encoding: .utf8)
    }

    @Test @MainActor func firstWorktreeIsPrimaryWithoutFlag() async throws {
        let root = (NSTemporaryDirectory() as NSString)
            .appendingPathComponent("crow-1218-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(atPath: root) }
        try configureWorkspace(devRoot: root)
        let wt = (root as NSString).appendingPathComponent("corveil/wt-1")
        try materialize(wt)

        let appState = AppState()
        let store = JSONStore.temporary()
        let session = Session(name: "crow-1218")
        appState.sessions.append(session)

        let resp = await router(appState: appState, store: store, devRoot: root).handle(
            request: JSONRPCRequest(id: 1, method: "add-worktree", params: [
                "session_id": .string(session.id.uuidString),
                "repo": .string("crow"),
                "path": .string(wt),
                "branch": .string("feature/crow-1218"),
            ]))
        #expect(resp.error == nil)
        #expect(resp.result?["primary"]?.boolValue == true)
        let stored = appState.worktrees(for: session.id)
        #expect(stored.count == 1)
        #expect(stored[0].isPrimary == true)
        #expect(stored[0].branch == "feature/crow-1218")
    }

    @Test @MainActor func secondWorktreeIsNotPrimaryWithoutFlag() async throws {
        let root = (NSTemporaryDirectory() as NSString)
            .appendingPathComponent("crow-1218-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(atPath: root) }
        try configureWorkspace(devRoot: root)
        let wt1 = (root as NSString).appendingPathComponent("corveil/wt-1")
        let wt2 = (root as NSString).appendingPathComponent("corveil/wt-2")
        try materialize(wt1)
        try materialize(wt2)

        let appState = AppState()
        let store = JSONStore.temporary()
        let session = Session(name: "crow-1218")
        appState.sessions.append(session)

        let r = router(appState: appState, store: store, devRoot: root)
        let first = await r.handle(request: JSONRPCRequest(id: 1, method: "add-worktree", params: [
            "session_id": .string(session.id.uuidString),
            "repo": .string("crow"),
            "path": .string(wt1),
            "branch": .string("feature/one"),
        ]))
        #expect(first.error == nil)
        #expect(first.result?["primary"]?.boolValue == true)

        let second = await r.handle(request: JSONRPCRequest(id: 2, method: "add-worktree", params: [
            "session_id": .string(session.id.uuidString),
            "repo": .string("other"),
            "path": .string(wt2),
            "branch": .string("feature/two"),
        ]))
        #expect(second.error == nil)
        #expect(second.result?["primary"]?.boolValue == false)

        let stored = appState.worktrees(for: session.id)
        #expect(stored.count == 2)
        #expect(stored[0].isPrimary == true)
        #expect(stored[1].isPrimary == false)
        #expect(appState.primaryWorktree(for: session.id)?.worktreePath == wt1)
    }

    @Test @MainActor func explicitPrimaryStillMarksFirst() async throws {
        let root = (NSTemporaryDirectory() as NSString)
            .appendingPathComponent("crow-1218-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(atPath: root) }
        try configureWorkspace(devRoot: root)
        let wt = (root as NSString).appendingPathComponent("corveil/wt-1")
        try materialize(wt)

        let appState = AppState()
        let session = Session(name: "crow-1218")
        appState.sessions.append(session)

        let resp = await router(appState: appState, store: JSONStore.temporary(), devRoot: root).handle(
            request: JSONRPCRequest(id: 1, method: "add-worktree", params: [
                "session_id": .string(session.id.uuidString),
                "repo": .string("crow"),
                "path": .string(wt),
                "branch": .string("feature/crow-1218"),
                "primary": .bool(true),
            ]))
        #expect(resp.error == nil)
        #expect(appState.worktrees(for: session.id).first?.isPrimary == true)
    }

    /// setup.sh's worktree exists before this call. Its first `git status`
    /// shouldn't read the files git wrote in the index's own second.
    @Test @MainActor func aWorktreeMadeBeforeTheCallGetsItsIndexSettled() async throws {
        let root = NSTemporaryDirectory() + "crow-index-\(UUID().uuidString)"
        defer { try? FileManager.default.removeItem(atPath: root) }
        try configureWorkspace(devRoot: root)
        let wt = root + "/corveil/wt-1"
        try FileManager.default.createDirectory(atPath: wt, withIntermediateDirectories: true)
        try Data("one\n".utf8).write(to: URL(fileURLWithPath: wt + "/a.txt"))
        for args in [["init", "-q"], ["add", "a.txt"]] {
            let git = Process()
            git.executableURL = URL(fileURLWithPath: "/usr/bin/env")
            git.arguments = ["git", "-C", wt] + args
            try git.run()
            git.waitUntilExit()
            try #require(git.terminationStatus == 0)
        }
        func second(_ path: String) throws -> Int {
            let date = try FileManager.default.attributesOfItem(atPath: path)[.modificationDate] as? Date
            return Int(try #require(date).timeIntervalSince1970)
        }
        // The last moment of its file's second, whenever the test ran.
        let file = try second(wt + "/a.txt")
        try FileManager.default.setAttributes(
            [.modificationDate: Date(timeIntervalSince1970: Double(file) + 0.9999)], ofItemAtPath: wt + "/.git/index")
        let appState = AppState()
        let session = Session(name: "index")
        appState.sessions.append(session)

        let resp = await router(appState: appState, store: JSONStore.temporary(), devRoot: root).handle(
            request: JSONRPCRequest(id: 1, method: "add-worktree", params: [
                "session_id": .string(session.id.uuidString),
                "repo": .string("crow"),
                "path": .string(wt),
                "branch": .string("main"),
            ]))
        #expect(resp.error == nil)
        for _ in 0..<200 where try second(wt + "/.git/index") <= file {
            try await Task.sleep(nanoseconds: 50_000_000)
        }
        #expect(try second(wt + "/.git/index") > file)
    }
}
