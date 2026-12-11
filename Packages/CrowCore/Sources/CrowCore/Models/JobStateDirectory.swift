import Foundation

/// Which directory a run's state directory is: its device and inode when
/// crowd made it. A directory the agent removed and made again, or moved in
/// from elsewhere, has another identity.
public struct JobStateDirectoryIdentity: Codable, Equatable, Sendable {
    public var device: UInt64
    public var inode: UInt64

    public init(device: UInt64, inode: UInt64) {
        self.device = device
        self.inode = inode
    }

    init(_ st: stat) {
        self.init(device: UInt64(truncatingIfNeeded: st.st_dev), inode: UInt64(truncatingIfNeeded: st.st_ino))
    }
}

/// The state directory crowd made for a run, held open from `create` until
/// the save.
///
/// The open descriptor is what makes the identity trustworthy. While it is
/// held, the directory's inode can't be freed, so no directory made in its
/// place can get the same device and inode. Without it, a filesystem that
/// hands a freed inode number out again (ext4 does, often at once) would let
/// a directory the agent removed and made again pass as crowd's. APFS never
/// reuses them, so a run resumed after a restart, which has only the
/// recorded identity, is checked as surely there.
public final class JobStateDirectoryHandle: Sendable {
    public let identity: JobStateDirectoryIdentity
    private let fd: Int32

    init(fd: Int32, identity: JobStateDirectoryIdentity) {
        self.fd = fd
        self.identity = identity
    }

    deinit { close(fd) }
}

/// A run's state directory as crowd makes, reads and removes it (#1709).
///
/// The directory is in the fresh Manager's own folder, which the agent can
/// write, so the agent can also put links there: replace `job-state` (or a
/// folder above it) with a symlink, or hard-link a file into it. crowd isn't
/// sandboxed, so a plain read would follow them and publish whatever they
/// point at to the shared repo. So every step here works on file descriptors:
///
/// - From the dev root down, every path component is opened `O_NOFOLLOW`. A
///   symlink anywhere below the dev root is refused, never followed.
/// - The state directory must be the one crowd made: the same device and
///   inode, pinned by the handle `create` returns (`JobStateDirectoryHandle`).
/// - Inside it, entries are looked at with `fstatat(AT_SYMLINK_NOFOLLOW)` and
///   opened `O_NOFOLLOW`. Only directories and regular files with one link
///   are read, and a file is read from the descriptor that was checked.
/// - Removal unlinks a link itself, never what it points at.
public enum JobStateDirectory {
    /// Make the run's state directory, `{devRoot}/.crow/managers/<id>/job-state`,
    /// holding exactly `files`, and return it held open. Keep the handle until
    /// the save (`read(sessionID:devRoot:made:)`). Folders that don't exist
    /// yet are made; the Manager's folder and the state directory are private
    /// to the operator (0700).
    ///
    /// - Throws: `JobStateError` when `files` break a cap or a path is unsafe
    ///   (before anything is made), or a component is a link; otherwise the
    ///   POSIX error.
    @discardableResult
    public static func create(
        sessionID: UUID, devRoot: String, files: [String: Data]
    ) throws -> JobStateDirectoryHandle {
        try JobStateFiles.validate(files)
        let parent = try openManagerFolder(sessionID: sessionID, devRoot: devRoot, create: true)
        defer { close(parent) }
        try removeTree(in: parent, name: stateName, path: stateName)
        guard mkdirat(parent, stateName, 0o700) == 0 else { throw posix("mkdir \(stateName)") }
        let dir = try openDirectory(in: parent, name: stateName, path: stateName)
        do {
            for path in files.keys.sorted() {
                try writeFile(files[path] ?? Data(), at: path, in: dir)
            }
            var st = stat()
            guard fstat(dir, &st) == 0 else { throw posix("stat \(stateName)") }
            // The handle owns `dir` from here.
            return JobStateDirectoryHandle(fd: dir, identity: JobStateDirectoryIdentity(st))
        } catch {
            close(dir)
            throw error
        }
    }

    /// Read the run's state directory, which must be the one `handle` holds,
    /// or nil when it (or a folder above it) is gone. The handle is kept alive
    /// through the read, so the check can't be fooled by inode reuse.
    public static func read(
        sessionID: UUID, devRoot: String, made handle: JobStateDirectoryHandle
    ) throws -> [String: Data]? {
        try withExtendedLifetime(handle) {
            try read(sessionID: sessionID, devRoot: devRoot, expecting: handle.identity)
        }
    }

    /// Read the run's state directory, or nil when it (or a folder above it)
    /// is gone. `identity`: the directory crowd made, for a run whose handle
    /// is gone (crowd restarted); nil reads whichever directory is there.
    ///
    /// - Throws: `JobStateError.notAFile` for a link or other non-file on the
    ///   way, `.replaced` for a directory crowd didn't make, `.linked` for a
    ///   file with another hard link, or a cap error.
    public static func read(
        sessionID: UUID, devRoot: String, expecting identity: JobStateDirectoryIdentity?
    ) throws -> [String: Data]? {
        let parent: Int32
        do {
            parent = try openManagerFolder(sessionID: sessionID, devRoot: devRoot, create: false)
        } catch Missing.component {
            return nil
        }
        defer { close(parent) }
        let dir: Int32
        do {
            dir = try openDirectory(in: parent, name: stateName, path: stateName)
        } catch Missing.component {
            return nil
        }
        defer { close(dir) }
        if let identity {
            var st = stat()
            guard fstat(dir, &st) == 0 else { throw posix("stat \(stateName)") }
            guard JobStateDirectoryIdentity(st) == identity else { throw JobStateError.replaced }
        }
        return try readTree(dir)
    }

    /// Remove the run's state directory, if it is there. A link in its place
    /// is unlinked; what it points at is left alone.
    public static func remove(sessionID: UUID, devRoot: String) {
        guard let parent = try? openManagerFolder(sessionID: sessionID, devRoot: devRoot, create: false) else { return }
        defer { close(parent) }
        try? removeTree(in: parent, name: stateName, path: stateName)
    }

    // MARK: - Reading a tree

    /// Every regular file under the open directory `dir`, by its path
    /// relative to it. Links and other non-files are refused, never followed.
    static func readTree(_ dir: Int32) throws -> [String: Data] {
        var files: [String: Data] = [:]
        var total = 0
        try walk(dir, prefix: "", files: &files, total: &total)
        // A file can't grow past the cap between its check and its read (it
        // is read from the checked descriptor, up to the cap), but check the
        // whole once more anyway.
        try JobStateFiles.validate(files)
        return files
    }

    private static func walk(_ dir: Int32, prefix: String, files: inout [String: Data], total: inout Int) throws {
        for name in try entries(of: dir) where !JobStateFiles.ignoredNames.contains(name) {
            let child = prefix.isEmpty ? name : prefix + "/" + name
            var st = stat()
            guard fstatat(dir, name, &st, AT_SYMLINK_NOFOLLOW) == 0 else { throw JobStateError.notAFile(child) }
            switch fileType(st) {
            case fileTypeDirectory:
                let sub = try openDirectory(in: dir, name: name, path: child)
                defer { close(sub) }
                try walk(sub, prefix: child, files: &files, total: &total)
            case fileTypeRegular:
                let fd = openat(dir, name, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
                guard fd >= 0 else { throw JobStateError.notAFile(child) }
                defer { close(fd) }
                var fst = stat()
                guard fstat(fd, &fst) == 0, fileType(fst) == fileTypeRegular else { throw JobStateError.notAFile(child) }
                // A hard link reads as a regular file, but its content may be
                // a file from outside the directory.
                guard fst.st_nlink == 1 else { throw JobStateError.linked(child) }
                let size = Int(fst.st_size)
                guard size <= JobStateFiles.maxFileBytes else {
                    throw JobStateError.fileTooLarge(path: child, bytes: size)
                }
                guard files.count < JobStateFiles.maxFiles else { throw JobStateError.tooManyFiles(files.count + 1) }
                let data = try readAll(fd, limit: JobStateFiles.maxFileBytes, path: child)
                total += data.count
                guard total <= JobStateFiles.maxTotalBytes else { throw JobStateError.tooLarge(bytes: total) }
                files[child] = data
            default:
                throw JobStateError.notAFile(child)
            }
        }
    }

    /// The names in `dir`, sorted, without `.` and `..`.
    private static func entries(of dir: Int32) throws -> [String] {
        let copy = dup(dir)
        guard copy >= 0 else { throw posix("dup") }
        guard let stream = fdopendir(copy) else {
            close(copy)
            throw posix("opendir")
        }
        defer { closedir(stream) }
        // `fdopendir` shares the offset of the descriptor it was given.
        rewinddir(stream)
        var names: [String] = []
        while let entry = readdir(stream) {
            var raw = entry.pointee.d_name
            let capacity = MemoryLayout.size(ofValue: raw)
            let name = withUnsafePointer(to: &raw) {
                $0.withMemoryRebound(to: CChar.self, capacity: capacity) { String(cString: $0) }
            }
            if name != "." && name != ".." { names.append(name) }
        }
        return names.sorted()
    }

    private static func readAll(_ fd: Int32, limit: Int, path: String) throws -> Data {
        var data = Data()
        var buffer = [UInt8](repeating: 0, count: 64 * 1024)
        while true {
            let n = buffer.withUnsafeMutableBytes { posixRead(fd, $0.baseAddress, $0.count) }
            if n < 0 {
                if errno == EINTR { continue }
                throw posix("read \(path)")
            }
            if n == 0 { return data }
            data.append(contentsOf: buffer[0..<n])
            guard data.count <= limit else { throw JobStateError.fileTooLarge(path: path, bytes: data.count) }
        }
    }

    // MARK: - Opening without following links

    static let stateName = "job-state"

    private enum Missing: Error { case component }

    /// `{devRoot}/.crow/managers/<id>`, opened one component at a time with
    /// `O_NOFOLLOW`. The dev root itself is the operator's setting, and may be
    /// reached through a link.
    private static func openManagerFolder(sessionID: UUID, devRoot: String, create: Bool) throws -> Int32 {
        var fd = open(devRoot, O_RDONLY | O_DIRECTORY | O_CLOEXEC)
        guard fd >= 0 else { throw errno == ENOENT ? Missing.component : posix("open \(devRoot)") }
        var path = ""
        for (name, mode) in [(".crow", mode_t(0o755)), ("managers", mode_t(0o755)), (sessionID.uuidString, mode_t(0o700))] {
            path = path.isEmpty ? name : path + "/" + name
            if create, mkdirat(fd, name, mode) != 0, errno != EEXIST {
                let error = posix("mkdir \(path)")
                close(fd)
                throw error
            }
            do {
                let next = try openDirectory(in: fd, name: name, path: path)
                close(fd)
                fd = next
            } catch {
                close(fd)
                throw error
            }
        }
        return fd
    }

    /// Open the directory `name` in `dir` without following a link.
    private static func openDirectory(in dir: Int32, name: String, path: String) throws -> Int32 {
        let fd = openat(dir, name, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        if fd >= 0 { return fd }
        switch errno {
        case ENOENT: throw Missing.component
        // A link (ELOOP; some systems report ENOTDIR or EMLINK) or a file.
        case ELOOP, ENOTDIR, EMLINK: throw JobStateError.notAFile(path)
        default: throw posix("open \(path)")
        }
    }

    // MARK: - Writing and removing

    /// Write `data` at the relative `path` under `dir`, making its folders.
    private static func writeFile(_ data: Data, at path: String, in dir: Int32) throws {
        let parts = path.split(separator: "/").map(String.init)
        var fd = dup(dir)
        guard fd >= 0 else { throw posix("dup") }
        defer { close(fd) }
        var sofar = ""
        for name in parts.dropLast() {
            sofar = sofar.isEmpty ? name : sofar + "/" + name
            if mkdirat(fd, name, 0o700) != 0, errno != EEXIST { throw posix("mkdir \(sofar)") }
            let next = try openDirectory(in: fd, name: name, path: sofar)
            close(fd)
            fd = next
        }
        guard let last = parts.last else { throw JobStateError.unsafePath(path) }
        let file = openat(fd, last, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o644)
        guard file >= 0 else { throw posix("create \(path)") }
        defer { close(file) }
        try data.withUnsafeBytes { raw in
            var offset = 0
            while offset < raw.count {
                let n = posixWrite(file, raw.baseAddress! + offset, raw.count - offset)
                if n < 0 {
                    if errno == EINTR { continue }
                    throw posix("write \(path)")
                }
                offset += n
            }
        }
    }

    /// Remove `name` from `dir`: a directory with everything in it, or a
    /// file or link by unlinking it. Missing is fine.
    private static func removeTree(in dir: Int32, name: String, path: String) throws {
        var st = stat()
        guard fstatat(dir, name, &st, AT_SYMLINK_NOFOLLOW) == 0 else {
            if errno == ENOENT { return }
            throw posix("stat \(path)")
        }
        if fileType(st) == fileTypeDirectory {
            let sub = try openDirectory(in: dir, name: name, path: path)
            do {
                for child in try entries(of: sub) {
                    try removeTree(in: sub, name: child, path: path + "/" + child)
                }
            } catch {
                close(sub)
                throw error
            }
            close(sub)
            guard unlinkat(dir, name, AT_REMOVEDIR) == 0 || errno == ENOENT else { throw posix("remove \(path)") }
        } else {
            guard unlinkat(dir, name, 0) == 0 || errno == ENOENT else { throw posix("remove \(path)") }
        }
    }

    // `S_IFMT` and friends import as different integer types on Darwin and
    // Glibc, so compare plain `Int`s (as `ReviewBodyPost` does).
    private static let fileTypeDirectory = 0o040000
    private static let fileTypeRegular = 0o100000
    private static func fileType(_ st: stat) -> Int { Int(st.st_mode) & 0o170000 }

    private static func posix(_ what: String) -> Error {
        let code = errno
        return NSError(
            domain: NSPOSIXErrorDomain, code: Int(code),
            userInfo: [NSLocalizedDescriptionKey: "\(what): \(String(cString: strerror(code)))"])
    }
}

// At file scope, so `read` and `write` are the POSIX calls, not
// `JobStateDirectory.read`.
private func posixRead(_ fd: Int32, _ buffer: UnsafeMutableRawPointer?, _ count: Int) -> Int {
    read(fd, buffer, count)
}

private func posixWrite(_ fd: Int32, _ buffer: UnsafeRawPointer, _ count: Int) -> Int {
    write(fd, buffer, count)
}
