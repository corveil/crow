import CrowCore
import Foundation
#if canImport(Glibc)
import Glibc
#endif

/// What stands at the path a session's record names, read from the file
/// system when the session is deleted. The path itself proves nothing: a
/// symlink, other letter case or another Unicode form can lead to a main clone
/// under a name that doesn't look like one.
///
/// Crow removes only what it can identify as its own: a linked worktree, or a
/// review clone. Everything else is ``other`` and stays.
enum SessionFolder: Equatable {
    /// Nothing is there.
    case missing
    /// A clone Crow made for a review: `crow-reviews/{repo}-pr-{N}`.
    case reviewClone
    /// A linked worktree, of whichever clone. Also one whose clone or whose
    /// record in it is gone, and one whose removal was cut short.
    case worktree
    /// A linked worktree someone protected with `git worktree lock`.
    case lockedWorktree
    /// A main clone, a submodule, a folder that holds the session's clone, or
    /// one with no sign of git in it.
    case other

    /// `clone` is the repository the session's record names. Only a review
    /// session's folder can be a review clone.
    static func at(_ path: String, clone: String, isReview: Bool) -> SessionFolder {
        guard path.hasPrefix("/") else { return .other }
        guard mode(of: path) != nil else { return .missing }
        if isReview, isReviewClone(path) { return .reviewClone }

        let record: String
        switch mode(of: path + "/.git") {
        case S_IFREG:
            guard let gitdir = worktreeRecord(namedBy: path) ?? worktreeRecord(of: path, in: clone) else { return .other }
            record = gitdir
        case nil:
            // `git worktree remove`, run by hand say, can lose this file before
            // the rest. Crow's own removal keeps it until the end.
            guard let gitdir = worktreeRecord(of: path, in: clone) else { return .other }
            record = gitdir
        default:
            return .other // a main clone's `.git` is a folder
        }
        if holds(path, clone) { return .other }
        if case .clone(let owner) = StartWorkCloneScan.linkedClone(ofWorktree: path), holds(path, owner) { return .other }
        return mode(of: record + "/locked") == nil ? .worktree : .lockedWorktree
    }

    /// Whether `path` is a real folder where Crow puts a review's clone. No
    /// workspace can be called `crow-reviews`.
    static func isReviewClone(_ path: String) -> Bool {
        let path = (path as NSString).standardizingPath as NSString
        return (path.deletingLastPathComponent as NSString).lastPathComponent == DevRootLayout.reviewsDirName
            && path.lastPathComponent.range(of: #"-pr-[0-9]+$"#, options: .regularExpression) != nil
            && mode(of: path as String) == S_IFDIR
    }

    /// The file type at `path`, of a symlink itself; `nil` when nothing is there.
    static func mode(of path: String) -> mode_t? {
        var info = stat()
        return lstat(path, &info) == 0 ? info.st_mode & S_IFMT : nil
    }

    /// The `{clone}/.git/worktrees/{name}` the `.git` file in `path` names. A
    /// submodule and a clone with a separate git folder have a `.git` file
    /// too, but theirs names a whole repository.
    private static func worktreeRecord(namedBy path: String) -> String? {
        guard let gitdir = StartWorkCloneScan.gitdir(ofWorktree: path),
              ((gitdir as NSString).deletingLastPathComponent as NSString).lastPathComponent == "worktrees",
              mode(of: gitdir) == nil || mode(of: gitdir + "/commondir") == S_IFREG
        else { return nil }
        return gitdir
    }

    /// The record `clone` has of a linked worktree at `path`.
    private static func worktreeRecord(of path: String, in clone: String) -> String? {
        let records = clone + "/.git/worktrees"
        let real = StartWorkCloneScan.realPath(path)
        return (try? FileManager.default.contentsOfDirectory(atPath: records))?
            .map { records + "/" + $0 }
            .first { record in
                guard let text = try? String(contentsOfFile: record + "/gitdir", encoding: .utf8) else { return false }
                let link = text.trimmingCharacters(in: .whitespacesAndNewlines)
                let folder = ((link.hasPrefix("/") ? link : record + "/" + link) as NSString).deletingLastPathComponent
                return StartWorkCloneScan.realPath(folder) == real
            }
    }

    private static func holds(_ path: String, _ clone: String) -> Bool {
        StartWorkCloneScan.realPath(clone).hasPrefix(StartWorkCloneScan.realPath(path) + "/")
    }
}
