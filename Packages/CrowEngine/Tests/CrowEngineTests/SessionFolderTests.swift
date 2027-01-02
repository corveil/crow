import CrowCore
import CrowPersistence
import Foundation
import Testing
@testable import CrowEngine

/// What a session delete must leave alone. In `WorktreeTrashTests`, because
/// that suite runs one test at a time and they share its removal queue. Real
/// repositories and folders, all in a temp directory.
extension WorktreeTrashTests {
    /// One delete as `deleteSession` prepares it, with and without the trash.
    /// Returns the error of the first that fails.
    private func cleanUp(
        _ f: Fixture, _ path: String, repo: String? = nil, branch: String = "feature/x", isReview: Bool = false
    ) -> String? {
        let row = SessionWorktree(
            sessionID: UUID(), repoName: "repo", repoPath: repo ?? f.clone, worktreePath: path, branch: branch)
        for trash in [f.trash, nil] {
            if let error = SessionService.performDiskCleanup(
                items: [.init(
                    repoPath: row.repoPath, worktreePath: path, branch: branch, isMainCheckout: row.isMainRepoCheckout)],
                isReview: isReview, ownership: .empty, trash: trash) { return error }
            WorktreeTrash.waitUntilIdle()
        }
        return nil
    }

    @MainActor private func service(_ f: Fixture, _ state: AppState) -> SessionService {
        let service = SessionService(
            store: JSONStore(directory: URL(fileURLWithPath: f.base + "/store")), appState: state)
        let dev = f.dev
        service.managerDevRoot = { dev }
        return service
    }

    @MainActor private func addSession(_ state: AppState, _ f: Fixture, _ path: String, branch: String) -> UUID {
        let session = Session(name: "__TEST__\(UUID().uuidString)", kind: .work)
        state.sessions.append(session)
        state.worktrees[session.id] = [SessionWorktree(
            sessionID: session.id, repoName: "repo", repoPath: f.clone, worktreePath: path, branch: branch)]
        return session.id
    }

    // MARK: - Main clones

    /// The path in the session's row, and the clone it names, under the dev
    /// root. APFS takes the two forms of "é" for the same name.
    private static let spellings = [
        ("linked/repo", "ws/repo"), ("ws/repo", "linked/repo"), // `linked` leads to `ws`
        ("ws/REPO", "ws/repo"), ("WS/repo", "ws/repo"),
        ("ws/cafe\u{301}", "ws/caf\u{E9}"), ("ws/caf\u{E9}", "ws/cafe\u{301}"),
        ("ws/alias", "ws/repo"), ("ws/alias/", "ws/repo"), // `alias` leads to `repo`
        ("ws/caf\u{E9}", "ws/repo"), // the row names another clone
        ("crow-reviews/repo-pr-1", "ws/repo"), // leads to `repo`
    ]

    @Test(arguments: spellings, [false, true])
    func aMainCloneStaysHoweverItsPathIsSpelled(_ row: (path: String, repo: String), isReview: Bool) throws {
        let f = try Fixture()
        let other = f.ws + "/caf\u{E9}"
        try SessionService.runShellSync(["git", "clone", "-q", f.clone, other])
        try FileManager.default.createDirectory(atPath: f.dev + "/crow-reviews", withIntermediateDirectories: true)
        for (link, target) in [
            ("/linked", f.ws), ("/ws/alias", f.clone), ("/crow-reviews/repo-pr-1", f.clone),
        ] { try FileManager.default.createSymbolicLink(atPath: f.dev + link, withDestinationPath: target) }

        #expect(cleanUp(f, f.dev + "/" + row.path, repo: f.dev + "/" + row.repo, isReview: isReview) == nil)
        for clone in [f.clone, other] { #expect(f.exists(clone + "/.git/HEAD") && f.exists(clone + "/file")) }
    }

    /// A `.git` that is a file, or none at all, doesn't make a folder Crow's.
    @Test(arguments: [false, true])
    func foldersThatAreNotAWorktreeStay(isReview: Bool) throws {
        let f = try Fixture()
        // A clone whose git folder is elsewhere, a bare one, a submodule.
        let separate = f.ws + "/separate", bare = f.ws + "/bare"
        try SessionService.runShellSync(
            ["git", "clone", "-q", "--separate-git-dir", f.base + "/gitdir", f.clone, separate])
        try SessionService.runShellSync(["git", "clone", "-q", "--bare", f.clone, bare])
        try f.git("-c", "protocol.file.allow=always", "submodule", "--quiet", "add", bare, "sub")
        // A clone in the folder of one of its own worktrees.
        let around = try f.addWorktree("around", in: f.base)
        try FileManager.default.createDirectory(atPath: around + "/inner", withIntermediateDirectories: true)
        try FileManager.default.moveItem(atPath: f.clone, toPath: around + "/inner/repo")
        let moved = around + "/inner/repo"
        try SessionService.runShellSync(["git", "-C", moved, "worktree", "repair", around])
        try f.write("x", to: f.ws + "/plain/file")

        for (path, file) in [
            (separate, "/file"), (bare, "/HEAD"), (moved + "/sub", "/file"),
            (around, "/inner/repo/.git/HEAD"), (f.ws + "/plain", "/file"),
            (f.ws, "/plain/file"), (f.dev, "/ws/plain/file"),
        ] {
            #expect(cleanUp(f, path, repo: moved, isReview: isReview) == nil)
            #expect(f.exists(path + file), "\(path)")
        }
    }

    // MARK: - Other people's worktrees

    /// `git worktree lock` is how someone says "don't delete this".
    @Test func aLockedWorktreeStaysAndTheDeleteSaysSo() throws {
        let f = try Fixture()
        let path = try f.addWorktree("repo-20-a")
        try f.git("worktree", "lock", path)
        #expect(try #require(cleanUp(f, path, branch: "feature/repo-20-a")).contains("is locked"))
        #expect(f.exists(path + "/node_modules/a/b/index.js"))
        #expect(try !f.git("branch", "--list", "feature/*").isEmpty)

        try f.git("worktree", "unlock", path)
        #expect(cleanUp(f, path, branch: "feature/repo-20-a") == nil)
        #expect(!f.exists(path))
    }

    /// A worktree whose folder is away for now, on an unmounted disk say, is
    /// still git's after another one is deleted.
    @Test(arguments: [false, true])
    func deletingOneWorktreeKeepsGitsRecordOfTheOthers(inPlace: Bool) throws {
        let f = try Fixture()
        let away = try f.addWorktree("repo-21-away")
        let path = try f.addWorktree("repo-21-b")
        try FileManager.default.moveItem(atPath: away, toPath: f.base + "/unmounted")
        #expect(f.delete(path, branch: "feature/repo-21-b", trash: inPlace ? nil : f.trash) == nil)
        #expect(!f.exists(path))
        #expect(try !f.git("worktree", "list").contains("repo-21-b"))

        try FileManager.default.moveItem(atPath: f.base + "/unmounted", toPath: away)
        #expect(try SessionService.runShellSync(["git", "-C", away, "branch", "--show-current"])
            .hasPrefix("feature/repo-21-away"))
    }

    /// The path is free as soon as git has removed the worktree. Whatever is
    /// made there next isn't this delete's. A git hook that runs when the
    /// branch goes stands in for a session that starts in that moment.
    @Test func whatIsMadeAtThePathDuringTheDeleteStays() throws {
        let f = try Fixture()
        let path = try f.addWorktree("repo-22-c")
        let hook = f.clone + "/.git/hooks/reference-transaction"
        try f.write("#!/bin/sh\nmkdir -p '\(path)' && echo new > '\(path)/new'\n", to: hook)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: hook)
        #expect(f.delete(path, branch: "feature/repo-22-c", trash: nil) == nil)
        #expect(f.names(path) == ["new"])
    }

    /// Two sessions in one worktree: the first delete leaves it to the other.
    @Test @MainActor func aWorktreeAnotherSessionUsesStays() async throws {
        let f = try Fixture()
        let path = try f.addWorktree("repo-23-d")
        try FileManager.default.createSymbolicLink(atPath: f.dev + "/linked", withDestinationPath: f.ws)
        let state = AppState()
        let first = addSession(state, f, path, branch: "feature/repo-23-d")
        let second = addSession(state, f, f.dev + "/linked/repo-23-d", branch: "feature/repo-23-d")
        let service = service(f, state)

        await service.deleteSession(id: first)
        #expect(state.sessions.map(\.id) == [second])
        #expect(f.exists(path + "/node_modules/a/b/index.js"))
        #expect(try !f.git("branch", "--list", "feature/*").isEmpty)

        await service.deleteSession(id: second)
        #expect(state.sessions.isEmpty)
        #expect(!f.exists(path))
    }

    // MARK: - What still goes

    /// Worktrees git no longer helps with: its record is gone, the clone is
    /// gone, or an earlier removal stopped after the `.git` file.
    @Test func aBrokenWorktreeIsStillRemoved() throws {
        let f = try Fixture()
        let pruned = try f.addWorktree("repo-24-pruned")
        try FileManager.default.removeItem(atPath: f.clone + "/.git/worktrees/repo-24-pruned")
        let cut = try f.addWorktree("repo-24-cut")
        try FileManager.default.removeItem(atPath: cut + "/.git")
        let orphan = try f.addWorktree("repo-24-orphan")
        for path in [pruned, cut] {
            #expect(cleanUp(f, path) == nil)
            #expect(!f.exists(path), "\(path)")
        }
        try FileManager.default.removeItem(atPath: f.clone)
        #expect(cleanUp(f, orphan) == nil)
        #expect(!f.exists(orphan))
        #expect(f.outsideSurvived)
    }

    /// A file in the way stops a removal in place half way. What is left is
    /// still known to be a worktree, so the delete that is tried again after
    /// the cause is fixed removes it. Many names, because what goes first
    /// depends on the order of the directory; without its record in the clone,
    /// only the `.git` file tells what the folder is.
    @Test(arguments: [false, true])
    func aRemovalThatStoppedHalfWayIsFinishedByTheNextDelete(pruned: Bool) throws {
        guard getuid() != 0 else { return } // root ignores folder permissions
        let f = try Fixture()
        let folders = ["vendor", "q2", "cache", "a", "zz", "build", "dist", "x1", "m", "logs", "tmp", "pods"]
        for (index, folder) in folders.enumerated() {
            let name = "repo-26-\(index)"
            let path = try f.addWorktree(name, in: f.base) // the trash doesn't take it from here
            try f.write("x", to: path + "/\(folder)/file")
            try FileManager.default.setAttributes([.posixPermissions: 0o555], ofItemAtPath: path + "/" + folder)
            if pruned { try FileManager.default.removeItem(atPath: f.clone + "/.git/worktrees/" + name) }

            let error = f.delete(path, branch: "feature/" + name, trash: f.trash)
            #expect(try #require(error, "\(folder)").contains(path + "/" + folder))
            #expect(f.names(path) == [".git", folder], "\(folder)")

            try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: path + "/" + folder)
            #expect(f.delete(path, branch: "feature/" + name, trash: f.trash) == nil)
            #expect(!f.exists(path), "\(folder)")
            #expect(try f.git("branch", "--list", "feature/" + name).isEmpty == !pruned)
        }
        #expect(try !f.git("worktree", "list").contains("repo-26"))
        #expect(f.outsideSurvived)
    }

    /// The folder is already gone: git's record of it and the branch go too.
    @Test func aWorktreeWhoseFolderIsGoneIsForgotten() throws {
        let f = try Fixture()
        let path = try f.addWorktree("repo-25-e")
        try FileManager.default.removeItem(atPath: path)
        #expect(f.delete(path, branch: "feature/repo-25-e", trash: f.trash) == nil)
        #expect(try !f.git("worktree", "list").contains("repo-25-e"))
        #expect(try f.git("branch", "--list", "feature/*").isEmpty)
    }
}
