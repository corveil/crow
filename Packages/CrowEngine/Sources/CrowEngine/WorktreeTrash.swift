import CrowCore
import Foundation
#if canImport(Glibc)
import Glibc
#endif

/// Where a deleted session's folder goes, so that the delete doesn't wait for
/// every file in it. ``discard(_:linkedTo:)`` renames
/// `{devRoot}/{folder}/{dir}` to `{devRoot}/{folder}/.crow-trash/{UUID}` and
/// the files are removed in the background, one folder at a time.
///
/// The trash sits beside what it takes, so the rename stays on one volume, and
/// one level deeper than any scan of the dev root reads, under a hidden name.
///
/// It takes only what it can name for certain: a real folder exactly two
/// levels under the dev root that is a review clone by its place and name, or a
/// worktree that git itself has registered at that path for that clone and that
/// isn't locked. For anything else it returns `false` having changed nothing,
/// and the caller decides (``SessionFolder``).
public struct WorktreeTrash: Sendable {
    static let folderName = ".crow-trash"
    /// Marks a folder that two starts could not empty. It is reported at each
    /// start and not tried again.
    static let stuckPrefix = "stuck-"

    /// One folder at a time, and with the disk priority macOS gives work
    /// nobody waits for.
    private static let queue = DispatchQueue(label: "crow.worktree-trash", qos: .background)
    /// Keeps an emptied trash folder from being removed between its creation
    /// and the rename into it.
    private static let folderLock = NSLock()

    /// The dev root with its symlinks resolved.
    private let root: String
    let retryPause: TimeInterval

    /// `nil` when `devRoot` isn't there.
    public init?(devRoot: String, retryPause: TimeInterval = 1) {
        guard let root = Self.realPath(devRoot), root != "/" else { return nil }
        self.root = root
        self.retryPause = retryPause
    }

    // MARK: - Deleting

    /// Move the folder at `path` out of the way and remove its files in the
    /// background. `clone` is the repository it must be a linked worktree of,
    /// and which forgets it; `nil` for a review clone, which belongs to no
    /// other.
    func discard(_ path: String, linkedTo clone: String?) -> Bool {
        guard let source = folder(at: path) else { return false }
        let record = clone.flatMap { Self.record(ofWorktree: source, in: $0) }
        guard clone == nil ? SessionFolder.isReviewClone(source) : record != nil else { return false }

        let trash = Self.join((source as NSString).deletingLastPathComponent, Self.folderName)
        let target = Self.join(trash, UUID().uuidString)
        // `rename(2)`, not `moveItem`: across volumes that one copies.
        let failure: Int32? = Self.folderLock.withLock {
            if mkdir(trash, 0o700) != 0, errno != EEXIST { return errno }
            guard Self.isRealFolder(trash) else { return ENOTDIR }
            return rename(source, target) == 0 ? nil : errno
        }
        if let failure {
            removeIfEmpty(trash)
            CrowLog.info("[WorktreeTrash] Could not rename \(source) (\(String(cString: strerror(failure)))); deleting it in place")
            return false
        }
        if let record {
            // Until its terminal closes, an agent may still be working in this
            // folder. Its git must not reach the metadata of a worktree that is
            // created again under the same name.
            try? "gitdir: /dev/null\n".write(toFile: Self.join(target, ".git"), atomically: true, encoding: .utf8)
            // Only this worktree's. `git worktree prune` would also drop every
            // other one whose folder is away, on an unmounted disk say.
            do { try FileManager.default.removeItem(atPath: record) } catch {
                CrowLog.info("[WorktreeTrash] Could not remove git's record of \(source) at \(record): \(error)")
            }
        }
        CrowLog.info("[WorktreeTrash] Moved \(source) to \(target)")
        Self.queue.async { [self] in
            if let problem = Self.remove(target, retryPause: retryPause) {
                CrowLog.error("[WorktreeTrash] \(source) is deleted, but some of its files could not be removed from \(target): \(problem). Crow tries once more at its next start.")
            }
            removeIfEmpty(trash)
        }
        return true
    }

    // MARK: - Leftovers

    /// At start, in the background: finish what a crash, a quit or a file that
    /// couldn't be removed left behind.
    public func removeLeftovers() {
        Self.queue.async { [self] in
            for folder in Self.names(in: root) where !folder.hasPrefix(".") {
                let parent = Self.join(root, folder)
                let trash = Self.join(parent, Self.folderName)
                guard Self.isRealFolder(parent), Self.isRealFolder(trash) else { continue }
                for name in Self.names(in: trash) { removeLeftover(name, in: trash) }
                removeIfEmpty(trash)
            }
        }
    }

    private func removeLeftover(_ name: String, in trash: String) {
        let path = Self.join(trash, name)
        // Only what `discard` named, and never through a symlink.
        let id = name.hasPrefix(Self.stuckPrefix) ? String(name.dropFirst(Self.stuckPrefix.count)) : name
        guard UUID(uuidString: id)?.uuidString == id, Self.isRealFolder(path) else { return }

        let advice = "Delete it yourself to free its space."
        if id != name {
            CrowLog.error("[WorktreeTrash] \(path) still holds files of a deleted session that Crow could not remove. \(advice)")
        } else if let problem = Self.remove(path, retryPause: retryPause) {
            let stuck = Self.join(trash, Self.stuckPrefix + name)
            let left = rename(path, stuck) == 0 ? stuck : path
            CrowLog.error("[WorktreeTrash] Could not remove \(left), files of a deleted session: \(problem). Crow won't try again. \(advice)")
        }
    }

    // MARK: - Removing

    /// Remove the folder `path` and all it holds. Returns the first failure if
    /// it is still there after three tries: an agent that is being stopped can
    /// still write into it during the first.
    ///
    /// With `keepingLink`, a worktree's `.git` file goes last, and only when
    /// nothing else is left: it is what ``SessionFolder`` knows a worktree by,
    /// so the next delete can tell what the rest of this one is.
    static func remove(_ path: String, keepingLink: Bool = false, retryPause: TimeInterval = 1) -> String? {
        var problem: String?
        for attempt in 0..<3 {
            if attempt > 0 { Thread.sleep(forTimeInterval: retryPause) }
            var removal: Removal
            repeat {
                removal = Removal(keepsLink: keepingLink)
                removal.removeFolder(Array(path.utf8CString), in: AT_FDCWD, path: path)
                guard isRealFolder(path) else { return nil }
            } while removal.movedUp
            problem = removal.problem ?? "it is not empty"
        }
        return problem
    }

    /// One pass over a folder. What can't be removed doesn't stop the rest.
    /// Each folder is opened by its name in the one above with `O_NOFOLLOW`, so
    /// the pass can't be led out of it, not even by a symlink that replaces a
    /// folder while it runs.
    ///
    /// Each level costs an open file and a stack frame, and a runaway tree can
    /// be thousands deep: enough to crash crowd, again at every start. So a
    /// folder at ``maxDepth`` is moved up into the top one for the next pass.
    private struct Removal {
        private static let maxDepth = 32

        /// Whether the top folder's `.git` file stays while anything else does.
        let keepsLink: Bool
        /// The first failure.
        private(set) var problem: String?
        /// Whether a deep folder now waits in the top one. Each pass makes what
        /// is left shallower, so this ends.
        private(set) var movedUp = false
        private var top: Int32 = -1

        init(keepsLink: Bool) { self.keepsLink = keepsLink }

        /// `path` is only for the report. Names stay bytes: on Linux they need
        /// not be UTF-8.
        mutating func removeFolder(_ name: [CChar], in parent: Int32, path: String, depth: Int = 0) {
            let folder = openat(parent, name, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
            if folder >= 0, let listing = fdopendir(folder) {
                defer { closedir(listing) }
                if depth == 0 { top = folder }
                // Read to the end first: removing while reading can skip some.
                var entries: [(name: [CChar], isFolder: Bool)] = []
                while let entry = readdir(listing) {
                    // By address: copying the whole `d_name` reads past a short entry.
                    let start = UnsafeRawPointer(entry).advanced(by: MemoryLayout<dirent>.offset(of: \.d_name)!)
                        .assumingMemoryBound(to: CChar.self)
                    let name = Array(UnsafeBufferPointer(start: start, count: strlen(start) + 1))
                    if strcmp(name, ".") == 0 || strcmp(name, "..") == 0 { continue }
                    entries.append((name, Self.isFolder(name, in: folder, type: Int32(entry.pointee.d_type))))
                }
                let link = keepsLink && depth == 0
                    ? entries.firstIndex { !$0.isFolder && strcmp($0.name, ".git") == 0 } : nil
                if let link { entries.remove(at: link) }
                for entry in entries {
                    let child = path + "/" + entry.name.withUnsafeBufferPointer { String(cString: $0.baseAddress!) }
                    if entry.isFolder, depth == Self.maxDepth {
                        if renameat(folder, entry.name, top, UUID().uuidString) == 0 {
                            movedUp = true
                        } else {
                            note(errno, at: child)
                        }
                    } else if entry.isFolder {
                        removeFolder(entry.name, in: folder, path: child, depth: depth + 1)
                    } else if unlinkat(folder, entry.name, 0) != 0 {
                        note(errno, at: child)
                    }
                }
                if link != nil, problem == nil, !movedUp, unlinkat(folder, ".git", 0) != 0 {
                    note(errno, at: path + "/.git")
                }
            } else {
                note(errno, at: path)
                if folder >= 0 { close(folder) }
            }
            if unlinkat(parent, name, AT_REMOVEDIR) != 0 { note(errno, at: path) }
        }

        private static func isFolder(_ name: [CChar], in folder: Int32, type: Int32) -> Bool {
            guard type == Int32(DT_UNKNOWN) else { return type == Int32(DT_DIR) }
            var info = stat()
            return fstatat(folder, name, &info, AT_SYMLINK_NOFOLLOW) == 0 && info.st_mode & S_IFMT == S_IFDIR
        }

        private mutating func note(_ error: Int32, at path: String) {
            if problem == nil, error != ENOENT { problem = "\(path): \(String(cString: strerror(error)))" }
        }
    }

    private func removeIfEmpty(_ trash: String) {
        Self.folderLock.withLock { _ = rmdir(trash) }
    }

    /// Wait for the removals asked for so far.
    static func waitUntilIdle() { queue.sync {} }

    /// Put `work` in line before the next removal, so a test can hold it back.
    static func runFirst(_ work: @escaping @Sendable () -> Void) { queue.async(execute: work) }

    // MARK: - What may be renamed

    /// The real path of `path` when it is a folder, not a symlink to one,
    /// exactly two levels under the dev root.
    private func folder(at path: String) -> String? {
        let name = (path as NSString).lastPathComponent
        guard path.hasPrefix("/"), !name.hasPrefix("."),
              let parent = Self.realPath((path as NSString).deletingLastPathComponent),
              (parent as NSString).deletingLastPathComponent == root,
              !(parent as NSString).lastPathComponent.hasPrefix(".")
        else { return nil }
        let source = Self.join(parent, name)
        return Self.isRealFolder(source) ? source : nil
    }

    /// Git's record of `path`, a folder in `clone`'s `.git/worktrees`, when it
    /// is a linked worktree of `clone` and not locked: what `git worktree
    /// remove` checks before it deletes one.
    private static func record(ofWorktree path: String, in clone: String) -> String? {
        let link = join(path, ".git")
        guard mode(of: link) == S_IFREG,
              case .clone(let owner) = StartWorkCloneScan.linkedClone(ofWorktree: path),
              owner == realPath(clone),
              let gitdir = StartWorkCloneScan.gitdir(ofWorktree: path),
              // Git's own record of where this worktree is. A copy of a
              // worktree's folder points at the original's.
              let recorded = try? String(contentsOfFile: join(gitdir, "gitdir"), encoding: .utf8)
        else { return nil }
        let back = recorded.trimmingCharacters(in: .whitespacesAndNewlines)
        guard realPath(back.hasPrefix("/") ? back : join(gitdir, back)) == realPath(link),
              mode(of: join(gitdir, "locked")) == nil
        else { return nil }
        return gitdir
    }

    // MARK: - Files

    private static func isRealFolder(_ path: String) -> Bool { mode(of: path) == S_IFDIR }

    private static func mode(of path: String) -> mode_t? { SessionFolder.mode(of: path) }

    private static func realPath(_ path: String) -> String? {
        guard let resolved = realpath(path, nil) else { return nil }
        defer { free(resolved) }
        return String(cString: resolved)
    }

    private static func names(in folder: String) -> [String] {
        (try? FileManager.default.contentsOfDirectory(atPath: folder))?.sorted() ?? []
    }

    private static func join(_ folder: String, _ name: String) -> String {
        (folder as NSString).appendingPathComponent(name)
    }
}
