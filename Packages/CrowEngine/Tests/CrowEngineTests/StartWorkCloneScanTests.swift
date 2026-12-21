import Foundation
import Testing
import CrowCore
@testable import CrowEngine

/// crow#1861: the workspace-folder scan follows linked worktrees back to
/// their main clone. Layouts are built by hand in a temp folder (ADR 0012):
/// a clone is a folder with `.git/config`; a worktree is a folder whose
/// `.git` file names `<clone>/.git/worktrees/<name>`, holding `commondir`.
@Suite("Start work: workspace folder scan (crow#1861)")
final class StartWorkCloneScanTests {
    let root: String

    init() throws {
        let base = StartWorkCloneScan.realPath(FileManager.default.temporaryDirectory.path)
        root = "\(base)/crow-1861-\(UUID().uuidString)"
        try FileManager.default.createDirectory(atPath: root, withIntermediateDirectories: true)
    }

    deinit { try? FileManager.default.removeItem(atPath: root) }

    private func write(_ path: String, _ text: String) throws {
        try FileManager.default.createDirectory(
            atPath: (path as NSString).deletingLastPathComponent, withIntermediateDirectories: true)
        try text.write(toFile: path, atomically: true, encoding: .utf8)
    }

    private func makeClone(_ path: String, origin: String) throws {
        try write("\(path)/.git/config", "[remote \"origin\"]\n\turl = \(origin)\n")
    }

    /// A worktree of `clone` at `path`, the way `git worktree add` lays it out.
    private func makeWorktree(_ path: String, of clone: String, relative: Bool = false) throws {
        let name = (path as NSString).lastPathComponent
        let gitdir = "\(clone)/.git/worktrees/\(name)"
        try write("\(gitdir)/commondir", "../..\n")
        try write("\(gitdir)/gitdir", "\(path)/.git\n")
        try write("\(path)/.git", "gitdir: \(relative ? relativePath(from: path, to: gitdir) : gitdir)\n")
    }

    private func relativePath(from: String, to: String) -> String {
        let a = from.split(separator: "/"), b = to.split(separator: "/")
        let common = zip(a, b).prefix { $0 == $1 }.count
        return (Array(repeating: "..", count: a.count - common) + b.dropFirst(common).map(String.init))
            .joined(separator: "/")
    }

    @Test func worktreesLeadToTheirCloneOutsideTheWorkspace() throws {
        let clone = "\(root)/bmlt-enabled/yap"
        try makeClone(clone, origin: "git@github.com:bmlt-enabled/yap.git")
        try makeWorktree("\(root)/personal/yap-1660-a", of: clone)
        try makeWorktree("\(root)/personal/yap-1685-b", of: clone, relative: true)

        let found = StartWorkCloneScan.scan("\(root)/personal")
        #expect(found == [StartWorkClone(
            name: "yap", path: clone, remote: StartWorkRemote(host: "github.com", slug: "bmlt-enabled/yap"),
            found: .throughWorktrees(["\(root)/personal/yap-1660-a", "\(root)/personal/yap-1685-b"]))])
    }

    @Test func aFolderCloneIsListedOnceAndFirst() throws {
        // crow's own layout: the clone and its worktrees share the folder.
        let own = "\(root)/corveil/crow"
        try makeClone(own, origin: "git@github.com:corveil/crow.git")
        try makeWorktree("\(root)/corveil/crow-1861-x", of: own)
        // And a worktree of another clone of the same repo, elsewhere.
        let other = "\(root)/elsewhere/crow"
        try makeClone(other, origin: "git@github.com:corveil/crow.git")
        try makeWorktree("\(root)/corveil/a-crow-2-y", of: other)

        let found = StartWorkCloneScan.scan("\(root)/corveil")
        #expect(found.map(\.path) == [own, other])
        #expect(found[0].found == .inFolder)
        #expect(found[1].found == .throughWorktrees(["\(root)/corveil/a-crow-2-y"]))
    }

    @Test func aDanglingOrUnreadableWorktreeIsSkippedNotFatal() throws {
        let gone = "\(root)/moved/yap"
        try write("\(root)/personal/yap-1-a/.git", "gitdir: \(gone)/.git/worktrees/yap-1-a\n")
        try write("\(root)/personal/yap-2-b/.git", "not a gitdir line\n")
        try FileManager.default.createDirectory(atPath: "\(root)/personal/plain", withIntermediateDirectories: true)
        let live = "\(root)/bmlt-enabled/web"
        try makeClone(live, origin: "git@github.com:bmlt-enabled/web.git")
        try makeWorktree("\(root)/personal/web-3-c", of: live)

        let found = StartWorkCloneScan.scan("\(root)/personal")
        #expect(found.map(\.path) == [live, gone, "\(root)/personal/yap-2-b"])
        #expect(found.filter(\.isUsable).map(\.path) == [live])
        #expect(found[1] == StartWorkClone(
            name: "yap", path: gone, remote: nil, found: .unreadable(worktrees: ["\(root)/personal/yap-1-a"])))
        #expect(found[2].name == "yap-2-b")
    }

    /// A real clone path under a symlinked devRoot is re-expressed under the
    /// devRoot as configured, which is what `crow add-worktree` compares.
    @Test func aRealPathUnderASymlinkedDevRootIsKept() throws {
        let real = "\(root)/real-dev"
        try FileManager.default.createDirectory(atPath: "\(real)/bmlt-enabled/yap", withIntermediateDirectories: true)
        let link = "\(root)/dev"
        try FileManager.default.createSymbolicLink(atPath: link, withDestinationPath: real)
        let clone = StartWorkClone(
            name: "yap", path: "\(real)/bmlt-enabled/yap", remote: nil, found: .throughWorktrees(["\(link)/personal/yap-1-a"]))
        #expect(StartWorkPlacement.underDevRoot(clone, devRoot: link)?.path == "\(link)/bmlt-enabled/yap")
        #expect(StartWorkPlacement.underDevRoot(clone, devRoot: "\(link)/")?.path == "\(link)/bmlt-enabled/yap")
        #expect(Validation.isPathWithinRoot("\(link)/bmlt-enabled/yap", root: link))
        #expect(StartWorkPlacement.underDevRoot(clone, devRoot: real)?.path == clone.path)
        #expect(StartWorkPlacement.underDevRoot(clone, devRoot: "\(root)/other") == nil)
    }

    @Test func aSubmoduleGitFileIsNotAWorktree() throws {
        try write("\(root)/ws/lib/.git", "gitdir: ../super/.git/modules/lib\n")
        #expect(StartWorkCloneScan.scan("\(root)/ws").isEmpty)
        #expect(StartWorkCloneScan.scan("\(root)/missing").isEmpty)
    }
}
