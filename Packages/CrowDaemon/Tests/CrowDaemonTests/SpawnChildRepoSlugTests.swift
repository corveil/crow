import CrowEngine
import Foundation
import Testing
@testable import CrowDaemon

/// crow#1941: `spawnChildRepoSlug`, the `owner/repo` that `spawn-child
/// --host` sends another machine when the repo is named by its folder, as
/// the new-session draft always names it. It reads the `origin` of the clone
/// `spawn-child` would take here. Real git in a temp folder, no network
/// (ADR 0012).
@Suite("spawn-child --host: a repo's owner/repo from its clone (crow#1941)")
final class SpawnChildRepoSlugTests {
    let root: String
    let devRoot: String
    let workspaceDir: String

    init() async throws {
        let base = FileManager.default.temporaryDirectory.path
        let real = realpath(base, nil).map { pointer -> String in
            defer { free(pointer) }
            return String(cString: pointer)
        } ?? base
        root = "\(real)/crow-1941-repo-slug-\(UUID().uuidString)"
        devRoot = "\(root)/dev"
        workspaceDir = "\(devRoot)/Acme"
        try FileManager.default.createDirectory(atPath: workspaceDir, withIntermediateDirectories: true)
    }

    deinit {
        // A config made unreadable below: give it back before removing.
        let locked = "\(workspaceDir)/locked/.git/config"
        try? FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: locked)
        try? FileManager.default.removeItem(atPath: root)
    }

    @discardableResult
    private static func git(_ args: [String], _ cwd: String) async throws -> String {
        let quiet = ["-c", "user.name=Crow Test", "-c", "user.email=test@example.com", "-c", "commit.gpgsign=false",
                     "-c", "core.hooksPath=/dev/null"]
        switch await ChildSpawnIO.live().git(quiet + args, cwd) {
        case .success(let out): return out
        case .failure(let error): throw error
        }
    }

    /// A clone at `path`, with `origin` set to `origin` when given.
    private func clone(_ path: String, origin: String?) async throws {
        try FileManager.default.createDirectory(atPath: path, withIntermediateDirectories: true)
        try await Self.git(["init", "-q", "-b", "main"], path)
        if let origin { try await Self.git(["remote", "add", "origin", origin], path) }
    }

    private func slug(_ repo: String, workspace: String = "Acme") -> String? {
        spawnChildRepoSlug(devRoot: devRoot, workspace: workspace, repo: repo)
    }

    @Test func aCloneIsFoundByItsFolderAndNamedByItsOrigin() async throws {
        try await clone("\(workspaceDir)/api", origin: "git@github.com:acme/backend.git")
        #expect(slug("api") == "acme/backend")
        // The repo's own name isn't a folder here.
        #expect(slug("backend") == nil)
    }

    @Test func theFolderMatchesInAnyCase() async throws {
        try await clone("\(workspaceDir)/Widgets", origin: "https://github.com/Acme/Widgets.git")
        #expect(slug("widgets") == "acme/widgets")
        #expect(slug("WIDGETS") == "acme/widgets")
        #expect(slug("Widgets") == "acme/widgets")
    }

    @Test func aWorktreeHereLeadsToItsClone() async throws {
        // The clone lives outside the workspace folder; only a worktree of it
        // is in there, as `spawn-child` finds it too.
        let elsewhere = "\(root)/elsewhere/tools"
        try await clone(elsewhere, origin: "https://gitlab.com/acme/platform/tools.git")
        try await Self.git(["commit", "-q", "--allow-empty", "-m", "first"], elsewhere)
        try await Self.git(["worktree", "add", "-q", "-b", "fix", "\(workspaceDir)/tools-12-fix"], elsewhere)
        #expect(slug("tools") == "acme/platform/tools")
        #expect(slug("tools-12-fix") == nil)
    }

    @Test func noCloneOfThatNameIsNil() async throws {
        try await clone("\(workspaceDir)/api", origin: "git@github.com:acme/backend.git")
        #expect(slug("gadgets") == nil)
        // A folder of that name that isn't a clone.
        try FileManager.default.createDirectory(atPath: "\(workspaceDir)/gadgets", withIntermediateDirectories: true)
        #expect(slug("gadgets") == nil)
        // A workspace with no folder here.
        #expect(slug("api", workspace: "Elsewhere") == nil)
    }

    @Test func anOriginThatCantBeReadIsNil() async throws {
        // No origin at all.
        try await clone("\(workspaceDir)/bare", origin: nil)
        #expect(slug("bare") == nil)
        // An origin that is a local path: no host, so no owner/repo.
        try await clone("\(workspaceDir)/local", origin: "/srv/git/local.git")
        #expect(slug("local") == nil)
        // A worktree whose clone is gone.
        let gone = "\(workspaceDir)/gizmos"
        try FileManager.default.createDirectory(atPath: gone, withIntermediateDirectories: true)
        try "gitdir: \(root)/gone/gizmos/.git/worktrees/gizmos\n"
            .write(toFile: "\(gone)/.git", atomically: true, encoding: .utf8)
        #expect(slug("gizmos") == nil)
        // A config this user can't read.
        try await clone("\(workspaceDir)/locked", origin: "git@github.com:acme/locked.git")
        let config = "\(workspaceDir)/locked/.git/config"
        try FileManager.default.setAttributes([.posixPermissions: 0o000], ofItemAtPath: config)
        if FileManager.default.isReadableFile(atPath: config) {
            // Run as root, the mode doesn't stop a read: nothing to check.
            #expect(slug("locked") == "acme/locked")
        } else {
            #expect(slug("locked") == nil)
        }
    }
}
