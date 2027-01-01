import CrowCore
import CrowPersistence
import Foundation
import Testing
#if canImport(Glibc)
import Glibc
#endif
@testable import CrowEngine

/// Deleting a session renames its folder into `.crow-trash` and removes the
/// files afterwards. Real repositories and folders, all in a temp directory.
/// One at a time: they share the removal queue, and some hold it back.
@Suite("WorktreeTrash", .serialized)
struct WorktreeTrashTests {
    /// `{temp}/dev/ws/repo`, a clone with one commit, and a folder outside the
    /// dev root that must survive everything.
    private final class Fixture {
        let base: String
        var dev: String { base + "/dev" }
        var ws: String { dev + "/ws" }
        var clone: String { ws + "/repo" }
        var outside: String { base + "/outside" }
        var trashFolder: String { ws + "/.crow-trash" }
        let trash: WorktreeTrash

        init() throws {
            let temp = StartWorkCloneScan.realPath(NSTemporaryDirectory())
            base = "\(temp)/crow-worktree-trash-\(UUID().uuidString)"
            try FileManager.default.createDirectory(atPath: base + "/dev/ws/repo", withIntermediateDirectories: true)
            try FileManager.default.createDirectory(atPath: base + "/outside", withIntermediateDirectories: true)
            trash = try #require(WorktreeTrash(devRoot: base + "/dev", retryPause: 0))
            try write("keep", to: outside + "/keep")
            try git("init", "-q", "-b", "main")
            try write("one", to: clone + "/file")
            try git("add", ".")
            try git("-c", "user.name=t", "-c", "user.email=t@example.com", "commit", "-q", "-m", "one")
        }

        deinit {
            WorktreeTrash.waitUntilIdle()
            _ = try? SessionService.runShellSync(["chmod", "-R", "u+rwx", base])
            try? FileManager.default.removeItem(atPath: base)
        }

        @discardableResult
        func git(_ args: String...) throws -> String {
            try SessionService.runShellSync(["git", "-C", clone] + args)
        }

        func write(_ text: String, to path: String) throws {
            try FileManager.default.createDirectory(
                atPath: (path as NSString).deletingLastPathComponent, withIntermediateDirectories: true)
            try text.write(toFile: path, atomically: true, encoding: .utf8)
        }

        /// A worktree with an uncommitted file, a dependency folder, and
        /// symlinks that lead outside.
        func addWorktree(_ name: String, in folder: String? = nil) throws -> String {
            let path = (folder ?? ws) + "/" + name
            try git("worktree", "add", "-q", path, "-b", "feature/\(name)", "--no-track", "main")
            try write("x", to: path + "/node_modules/a/b/index.js")
            try FileManager.default.createSymbolicLink(atPath: path + "/out-dir", withDestinationPath: outside)
            try FileManager.default.createSymbolicLink(atPath: path + "/node_modules/out-file", withDestinationPath: outside + "/keep")
            return path
        }

        func delete(_ path: String, branch: String, trash: WorktreeTrash?) -> String? {
            SessionService.performDiskCleanup(
                items: [.init(repoPath: clone, worktreePath: path, branch: branch, isMainCheckout: false)],
                isReview: false, ownership: .empty, trash: trash)
        }

        func exists(_ path: String) -> Bool {
            (try? FileManager.default.attributesOfItem(atPath: path)) != nil
        }

        func names(_ path: String) -> [String] {
            ((try? FileManager.default.contentsOfDirectory(atPath: path)) ?? []).sorted()
        }

        /// Run `body` with the removals held back.
        func beforeRemoval(_ body: () throws -> Void) rethrows {
            let hold = DispatchSemaphore(value: 0)
            WorktreeTrash.runFirst { hold.wait() }
            defer { hold.signal() }
            try body()
        }

        var outsideSurvived: Bool { (try? String(contentsOfFile: outside + "/keep", encoding: .utf8)) == "keep" }
    }

    // MARK: - The normal delete

    @Test func deletesAWorktreeWithItsBranchAndLeavesWhatItsSymlinksPointTo() throws {
        let f = try Fixture()
        let path = try f.addWorktree("repo-1-a")

        #expect(f.delete(path, branch: "feature/repo-1-a", trash: f.trash) == nil)
        #expect(!f.exists(path))
        #expect(try !f.git("worktree", "list").contains("repo-1-a"))
        #expect(try f.git("branch", "--list", "feature/*").isEmpty)

        WorktreeTrash.waitUntilIdle()
        #expect(f.names(f.ws) == ["repo"]) // no `.crow-trash` left
        #expect(f.outsideSurvived)
        #expect(f.exists(f.clone + "/file"))
    }

    @Test func theSamePathAndBranchCanBeUsedAgainAtOnce() throws {
        let f = try Fixture()
        for round in 0..<5 {
            let path = try f.addWorktree("repo-2-b")
            try f.write("\(round)", to: path + "/round")
            #expect(f.delete(path, branch: "feature/repo-2-b", trash: f.trash) == nil)
        }
        let again = try f.addWorktree("repo-2-b")
        WorktreeTrash.waitUntilIdle()
        #expect(f.exists(again + "/file"))
        #expect(!f.exists(again + "/round"))
        #expect(try SessionService.runShellSync(["git", "-C", again, "status", "--porcelain"]).contains("node_modules"))
    }

    /// An agent can still be working in the folder after the rename. Its git
    /// must not find the metadata a new worktree of the same name now has.
    @Test func gitInTheMovedFolderCannotReachANewWorktree() throws {
        let f = try Fixture()
        let path = try f.addWorktree("repo-3-c")
        try f.beforeRemoval {
            #expect(f.delete(path, branch: "feature/repo-3-c", trash: f.trash) == nil)
            let moved = f.trashFolder + "/" + (try #require(f.names(f.trashFolder).first))
            #expect(f.exists(moved + "/file"))
            _ = try f.addWorktree("repo-3-c")
            #expect(throws: (any Error).self) { try SessionService.runShellSync(["git", "-C", moved, "add", "-A"]) }
        }
    }

    @Test func aReviewCloneIsMovedToo() throws {
        let f = try Fixture()
        let clone = f.dev + "/crow-reviews/repo-pr-7"
        _ = try SessionService.runShellSync(["git", "clone", "-q", f.clone, clone])
        try FileManager.default.createSymbolicLink(atPath: clone + "/out", withDestinationPath: f.outside)
        let item = SessionService.WorktreeCleanupItem(
            repoPath: clone, worktreePath: clone, branch: "main", isMainCheckout: true)
        f.beforeRemoval {
            #expect(SessionService.performDiskCleanup(
                items: [item], isReview: true, ownership: .empty, trash: f.trash) == nil)
            #expect(!f.exists(clone))
            #expect(f.names(f.dev + "/crow-reviews/.crow-trash").count == 1)
        }
        WorktreeTrash.waitUntilIdle()
        #expect(f.names(f.dev + "/crow-reviews").isEmpty)
        #expect(f.outsideSurvived)
    }

    /// The whole delete, through the service.
    @Test @MainActor func deleteSessionMovesTheFolder() async throws {
        let f = try Fixture()
        let path = try f.addWorktree("repo-4-d")
        let session = Session(name: "__TEST__Trash", kind: .work)
        let state = AppState()
        state.sessions = [session]
        state.worktrees[session.id] = [SessionWorktree(
            sessionID: session.id, repoName: "repo", repoPath: f.clone, worktreePath: path, branch: "feature/repo-4-d")]
        let service = SessionService(
            store: JSONStore(directory: URL(fileURLWithPath: f.base + "/store")), appState: state)
        let dev = f.dev
        service.managerDevRoot = { dev }
        // The delete must return while the removal is still waiting.
        let hold = DispatchSemaphore(value: 0)
        WorktreeTrash.runFirst { hold.wait() }

        await service.deleteSession(id: session.id)
        #expect(state.sessions.isEmpty)
        #expect(!f.exists(path))
        #expect(f.names(f.trashFolder).count == 1)
        hold.signal()
        WorktreeTrash.waitUntilIdle()
        #expect(!f.exists(f.trashFolder))
    }

    // MARK: - What is never renamed

    @Test func refusesWhatIsNotARegisteredWorktreeInAWorkspaceFolder() throws {
        let f = try Fixture()
        func refused(_ path: String, _ clone: String? = nil) -> Bool {
            !f.trash.discard(path, linkedTo: clone ?? f.clone) && !f.exists(f.trashFolder)
        }
        // The main clone, however it is spelled.
        #expect(refused(f.clone))
        #expect(refused(f.clone + "/"))
        try FileManager.default.createSymbolicLink(atPath: f.ws + "/alias", withDestinationPath: f.clone)
        #expect(refused(f.ws + "/alias"))
        // A plain folder, a copy of a worktree, another clone's worktree.
        try f.write("x", to: f.ws + "/plain/file")
        #expect(refused(f.ws + "/plain"))
        let path = try f.addWorktree("repo-5-e")
        try FileManager.default.copyItem(atPath: path, toPath: f.ws + "/copy")
        #expect(refused(f.ws + "/copy"))
        #expect(refused(path, f.outside))
        // A symlink to a worktree.
        try FileManager.default.createSymbolicLink(atPath: f.ws + "/link", withDestinationPath: path)
        #expect(refused(f.ws + "/link"))
        // Outside the workspace folders: beside the dev root, in it, too deep.
        for folder in [f.base, f.dev, f.ws + "/deep"] {
            let name = "w\(UUID().uuidString.prefix(8))"
            #expect(refused(try f.addWorktree(name, in: folder)))
            #expect(f.exists("\(folder)/\(name)/file"))
        }
        // The dev root, a workspace folder, nothing, a relative path.
        for path in [f.dev, f.ws, f.ws + "/..", f.ws + "/missing", "ws/repo-5-e", ""] {
            #expect(!f.trash.discard(path, linkedTo: nil), "\(path)")
        }
        // Git's own lock.
        _ = try f.git("worktree", "lock", path)
        #expect(refused(path))
        _ = try f.git("worktree", "unlock", path)
        #expect(f.trash.discard(path, linkedTo: f.clone))
    }

    /// A workspace folder that is a symlink may be on another volume, and the
    /// clean-up at start never goes through one.
    @Test func refusesAWorkspaceFolderThatLeadsElsewhere() throws {
        let f = try Fixture()
        try FileManager.default.createSymbolicLink(atPath: f.dev + "/linked", withDestinationPath: f.outside)
        let path = try f.addWorktree("repo-6-f", in: f.dev + "/linked")
        #expect(!f.trash.discard(path, linkedTo: f.clone))
        // Deleted all the same, as before.
        #expect(f.delete(path, branch: "feature/repo-6-f", trash: f.trash) == nil)
        #expect(!f.exists(path))
        #expect(f.names(f.outside) == ["keep"])
    }

    @Test func neverMovesIntoATrashFolderThatIsASymlink() throws {
        let f = try Fixture()
        let path = try f.addWorktree("repo-7-g")
        try FileManager.default.createSymbolicLink(atPath: f.trashFolder, withDestinationPath: f.outside)
        try f.write("x", to: f.outside + "/\(UUID().uuidString)/file")
        let before = f.names(f.outside)
        #expect(!f.trash.discard(path, linkedTo: f.clone))
        f.trash.removeLeftovers()
        WorktreeTrash.waitUntilIdle()
        #expect(f.names(f.outside) == before)
    }

    /// The rename fails: the folder is removed in place, as before.
    @Test func fallsBackWhenTheFolderCannotBeRenamed() throws {
        let f = try Fixture()
        let path = try f.addWorktree("repo-8-h")
        try f.write("a file where the trash folder goes", to: f.trashFolder)
        #expect(f.delete(path, branch: "feature/repo-8-h", trash: f.trash) == nil)
        #expect(!f.exists(path))
        #expect(try f.git("branch", "--list", "feature/*").isEmpty)
        #expect(f.exists(f.trashFolder))
    }

    // MARK: - Leftovers

    @Test func removesOnlyItsOwnLeftoversAtStart() throws {
        let f = try Fixture()
        let mine = f.trashFolder + "/" + UUID().uuidString
        try f.write("x", to: mine + "/a/file")
        try FileManager.default.createSymbolicLink(atPath: mine + "/a/out", withDestinationPath: f.outside)
        // Not Crow's: another name, a file, a symlink with the right name, and
        // the same things under folders the clean-up doesn't go into.
        try f.write("x", to: f.trashFolder + "/notes/file")
        try f.write("x", to: f.trashFolder + "/" + UUID().uuidString)
        try FileManager.default.createSymbolicLink(
            atPath: f.trashFolder + "/" + UUID().uuidString, withDestinationPath: f.outside)
        let deep = f.clone + "/.crow-trash/" + UUID().uuidString + "/file"
        try f.write("x", to: deep)
        try f.write("x", to: f.outside + "/.crow-trash/" + UUID().uuidString + "/file")
        try FileManager.default.createSymbolicLink(atPath: f.dev + "/linked", withDestinationPath: f.outside)
        let others = f.names(f.trashFolder).filter { !mine.hasSuffix($0) }
        let outside = try FileManager.default.subpathsOfDirectory(atPath: f.outside)

        f.trash.removeLeftovers()
        WorktreeTrash.waitUntilIdle()

        #expect(f.names(f.trashFolder) == others)
        #expect(others.count == 3)
        #expect(f.exists(deep))
        #expect(try FileManager.default.subpathsOfDirectory(atPath: f.outside) == outside)
        #expect(f.outsideSurvived)
    }

    /// A very deep tree must not exhaust the removal thread's stack: that
    /// crashes crowd, and again at each start. 1,000 levels are enough in a
    /// debug build, and macOS takes long to make more. Two deep branches, so
    /// that more than one folder is moved up in a pass.
    @Test func removesAVeryDeepTree() throws {
        let f = try Fixture()
        let left = f.trashFolder + "/" + UUID().uuidString
        for (branch, levels) in [("a", 1000), ("b", 100)] {
            try f.write("x", to: left + "/\(branch)/file")
            // Each folder from the one above: the whole path is too long to open.
            var folder = open(left + "/" + branch, O_RDONLY | O_DIRECTORY)
            for _ in 0..<levels {
                try #require(mkdirat(folder, "d", 0o755) == 0)
                let next = openat(folder, "d", O_RDONLY | O_DIRECTORY)
                try #require(next >= 0)
                close(folder)
                folder = next
            }
            try #require(symlinkat(f.outside, folder, "out") == 0)
            close(folder)
        }

        f.trash.removeLeftovers()
        WorktreeTrash.waitUntilIdle()
        #expect(!f.exists(f.trashFolder))
        #expect(f.outsideSurvived)
    }

    /// A file that can't be removed costs one more try at the next start, then
    /// the folder is marked and left alone. Everything else in it goes.
    @Test func aFileThatCannotBeRemovedIsNotRetriedForEver() throws {
        guard getuid() != 0 else { return } // root ignores folder permissions
        let f = try Fixture()
        let path = try f.addWorktree("repo-9-i")
        try f.write("x", to: path + "/cache/file")
        try FileManager.default.setAttributes([.posixPermissions: 0o555], ofItemAtPath: path + "/cache")

        #expect(f.delete(path, branch: "feature/repo-9-i", trash: f.trash) == nil)
        WorktreeTrash.waitUntilIdle()
        #expect(!f.exists(path))
        let left = try #require(f.names(f.trashFolder).first)
        #expect(UUID(uuidString: left) != nil)
        #expect(f.names(f.trashFolder + "/" + left) == ["cache"])

        for _ in 0..<2 {
            f.trash.removeLeftovers()
            WorktreeTrash.waitUntilIdle()
            #expect(f.names(f.trashFolder) == ["stuck-" + left])
        }
        // Not tried again, even once it could be removed.
        try FileManager.default.setAttributes(
            [.posixPermissions: 0o755], ofItemAtPath: f.trashFolder + "/stuck-\(left)/cache")
        f.trash.removeLeftovers()
        WorktreeTrash.waitUntilIdle()
        #expect(f.exists(f.trashFolder + "/stuck-\(left)/cache/file"))
    }
}
