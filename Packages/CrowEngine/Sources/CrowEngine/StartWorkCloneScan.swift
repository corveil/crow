import Foundation
#if canImport(Glibc)
import Glibc
#endif

/// Step 2's scan of one workspace folder for the clones it leads to
/// (crow#1861).
///
/// A folder with a `.git` **directory** is a main clone, as before. A folder
/// with a `.git` **file** is a linked worktree: its `gitdir:` line names
/// `<clone>/.git/worktrees/<name>`, whose `commondir` leads back to
/// `<clone>/.git`. That main clone is listed too, wherever it sits (an
/// operator may keep the clone in a folder that is not a workspace and its
/// worktrees in one that is), once, by its real path, credited to this
/// workspace. A clone the folder already holds is not listed twice.
///
/// A worktree whose `.git` file can't be read, or whose clone is missing,
/// never fails the scan: it becomes an `.unreadable` entry, which
/// `StartWorkPlacement.resolve` never matches but names in its error. A
/// `.git` file that is no linked worktree's (a submodule's, a bare clone's)
/// is skipped.
public enum StartWorkCloneScan {
    public static func scan(_ dir: String) -> [StartWorkClone] {
        let fm = FileManager.default
        guard let names = try? fm.contentsOfDirectory(atPath: dir) else { return [] }
        var inFolder: [StartWorkClone] = []
        var inFolderReal: Set<String> = []
        // Keyed by the clone's real path, in first-seen order.
        var throughOrder: [String] = []
        var through: [String: [String]] = [:]
        var brokenOrder: [String] = []
        var broken: [String: (name: String, worktrees: [String])] = [:]

        for name in names.sorted() where !name.hasPrefix(".") {
            let path = "\(dir)/\(name)"
            var isDir: ObjCBool = false
            guard fm.fileExists(atPath: "\(path)/.git", isDirectory: &isDir) else { continue }
            if isDir.boolValue {
                inFolder.append(StartWorkClone(name: name, path: path, remote: origin(ofClone: path)))
                inFolderReal.insert(realPath(path))
                continue
            }
            switch linkedClone(ofWorktree: path) {
            case .notAWorktree:
                continue
            case .clone(let clone):
                if through[clone] == nil { throughOrder.append(clone) }
                through[clone, default: []].append(path)
            case .unreadable(let pointsTo):
                let key = pointsTo ?? path
                if broken[key] == nil {
                    brokenOrder.append(key)
                    broken[key] = ((pointsTo.map { ($0 as NSString).lastPathComponent }) ?? name, [])
                }
                broken[key]?.worktrees.append(path)
            }
        }

        let viaWorktrees = throughOrder.filter { !inFolderReal.contains($0) }.map { clone in
            StartWorkClone(
                name: (clone as NSString).lastPathComponent, path: clone, remote: origin(ofClone: clone),
                found: .throughWorktrees(through[clone] ?? []))
        }
        let unreadable = brokenOrder.compactMap { key in
            broken[key].map { entry in
                StartWorkClone(name: entry.name, path: key, remote: nil, found: .unreadable(worktrees: entry.worktrees))
            }
        }
        return inFolder + viaWorktrees + unreadable
    }

    enum Link: Equatable {
        /// The `.git` file names no linked worktree's gitdir.
        case notAWorktree
        /// The main clone's real path.
        case clone(String)
        /// The worktree's clone can't be read; the path it points to, when
        /// the `.git` file said.
        case unreadable(pointsTo: String?)
    }

    /// Where a linked worktree's `.git` file leads.
    static func linkedClone(ofWorktree worktree: String) -> Link {
        guard let gitdir = gitdir(ofWorktree: worktree) else { return .unreadable(pointsTo: nil) }

        // `commondir` is git's own link from a worktree's gitdir to the
        // clone's `.git`; with the gitdir gone, fall back to its shape.
        let commonDir: String
        if let common = try? String(contentsOfFile: "\(gitdir)/commondir", encoding: .utf8)
            .trimmingCharacters(in: .whitespacesAndNewlines), !common.isEmpty {
            commonDir = absolute(common, from: gitdir)
        } else if let range = gitdir.range(of: "/.git/worktrees/", options: .backwards) {
            commonDir = String(gitdir[..<range.lowerBound]) + "/.git"
        } else {
            return .notAWorktree
        }
        // A bare clone's common dir is not a `.git` folder: no checkout to
        // hand `setup.sh` as `--repo-path`.
        guard (commonDir as NSString).lastPathComponent == ".git" else { return .notAWorktree }
        let clone = (commonDir as NSString).deletingLastPathComponent
        var isDir: ObjCBool = false
        guard FileManager.default.fileExists(atPath: "\(clone)/.git", isDirectory: &isDir), isDir.boolValue
        else { return .unreadable(pointsTo: clone) }
        return .clone(realPath(clone))
    }

    /// The folder a `.git` file's `gitdir:` line names, or nil when it can't
    /// be read.
    static func gitdir(ofWorktree worktree: String) -> String? {
        guard let text = try? String(contentsOfFile: "\(worktree)/.git", encoding: .utf8),
              let line = text.split(whereSeparator: \.isNewline).first(where: { $0.hasPrefix("gitdir:") })
        else { return nil }
        let raw = line.dropFirst("gitdir:".count).trimmingCharacters(in: .whitespaces)
        return raw.isEmpty ? nil : absolute(raw, from: worktree)
    }

    public static func origin(ofClone clone: String) -> StartWorkRemote? {
        (try? String(contentsOfFile: "\(clone)/.git/config", encoding: .utf8))
            .flatMap(StartWorkRemote.originURL(fromGitConfig:))
            .flatMap(StartWorkRemote.parse)
    }

    /// `path` made absolute against `base` and standardized (`..` removed).
    private static func absolute(_ path: String, from base: String) -> String {
        let joined = path.hasPrefix("/") ? path : "\(base)/\(path)"
        return (joined as NSString).standardizingPath
    }

    /// The path with every symlink resolved, or the path itself when it
    /// can't be.
    static func realPath(_ path: String) -> String {
        guard let resolved = realpath(path, nil) else { return path }
        defer { free(resolved) }
        return String(cString: resolved)
    }
}
