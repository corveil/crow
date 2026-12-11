import Foundation

// A shared fresh-Manager job's state (#1709, ADR 0036's job state amendment):
// the few small files a loop such as `/crow-backlog-brief` keeps from one run
// to the next. Each run gets its own directory, `$CROW_JOB_STATE_DIR`. Crow
// fills it from the shared jobs repo before the run's first prompt and saves
// it back once the run's last turn ends, so the next run, on whichever
// machine claims the period, starts from it.

/// Where a run's state directory lives on this machine.
///
/// Inside the fresh Manager's own directory, `{devRoot}/.crow/managers/<id>/`
/// (`ManagerIdentity`), which is its working directory: a sandboxed agent
/// (Claude Code's sandbox, Codex's workspace-write) and its file tools can
/// write there without leave, as they can't under crowd's `$TMPDIR`.
public enum JobStatePaths {
    /// The environment variable that names a run's state directory.
    public static let environmentKey = "CROW_JOB_STATE_DIR"

    /// Every extra Manager's directory lives here, one per session id
    /// (`ManagerIdentity.directory`).
    public static func managersRoot(devRoot: String) -> URL {
        URL(fileURLWithPath: devRoot, isDirectory: true)
            .appendingPathComponent(".crow/managers", isDirectory: true)
    }

    /// One run's state directory, in the Manager the run opens.
    public static func dir(sessionID: UUID, devRoot: String) -> URL {
        managersRoot(devRoot: devRoot)
            .appendingPathComponent(sessionID.uuidString, isDirectory: true)
            .appendingPathComponent("job-state", isDirectory: true)
    }

    /// `CROW_JOB_STATE_DIR` for a session's terminals: set only when the
    /// session is a shared job's run, which is when its directory exists.
    /// Read at each terminal launch, so a Manager whose pane is rebuilt keeps
    /// it. Nil `devRoot` (none configured): never set.
    public static func environment(sessionID: UUID, devRoot: String?) -> [String: String] {
        guard let devRoot else { return [:] }
        let dir = dir(sessionID: sessionID, devRoot: devRoot)
        var isDirectory: ObjCBool = false
        guard FileManager.default.fileExists(atPath: dir.path, isDirectory: &isDirectory),
              isDirectory.boolValue else { return [:] }
        return [environmentKey: dir.path]
    }
}

/// crowd's record of a run's restore, kept until the run's state is saved.
/// It outlives crowd, so a run cut off by a restart is still saved (or
/// reported unsaved) on the next start.
///
/// It lives in crowd's own data folder (beside `store.json`), never in the
/// Manager's folder: the agent can write there, and a record it could edit
/// would let it save its files as another job's state.
public struct JobStateRunRecord: Codable, Equatable, Sendable {
    public var jobID: UUID
    public var jobName: String
    /// The version restored; nil when the job had no state yet.
    public var version: String?
    public var restoredAt: Date
    /// The state directory crowd made for the run. A save refuses any other.
    public var directory: JobStateDirectoryIdentity

    public init(
        jobID: UUID, jobName: String, version: String?, restoredAt: Date, directory: JobStateDirectoryIdentity
    ) {
        self.jobID = jobID
        self.jobName = jobName
        self.version = version
        self.restoredAt = restoredAt
        self.directory = directory
    }

    /// The record of the run in Manager `sessionID`, in `folder`.
    public static func url(sessionID: UUID, in folder: URL) -> URL {
        folder.appendingPathComponent("\(sessionID.uuidString).json", isDirectory: false)
    }

    public static func load(from url: URL) throws -> JobStateRunRecord {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return try decoder.decode(JobStateRunRecord.self, from: Data(contentsOf: url))
    }

    public func write(to url: URL) throws {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = [.sortedKeys]
        try encoder.encode(self).write(to: url, options: .atomic)
    }
}

/// Why a job's state can't be saved or restored.
public enum JobStateError: Error, LocalizedError, Equatable {
    case fileTooLarge(path: String, bytes: Int)
    case tooManyFiles(Int)
    case tooLarge(bytes: Int)
    /// A symlink, or anything else that isn't a regular file or a directory.
    /// A link is refused rather than followed, so a run can't publish a file
    /// from outside its directory to the shared repo.
    case notAFile(String)
    /// A path that would land outside the directory, or can't be a file name.
    case unsafePath(String)
    /// A file with another hard link: its content may be a file from outside
    /// the directory.
    case linked(String)
    /// The state directory isn't the one crowd made for the run: removed and
    /// made again, or moved in from elsewhere.
    case replaced

    public var errorDescription: String? {
        switch self {
        case .fileTooLarge(let path, let bytes):
            "\(path) is \(bytes) bytes, over the \(JobStateFiles.maxFileBytes)-byte cap for one job state file"
        case .tooManyFiles(let count):
            "The job state holds \(count) files, over the cap of \(JobStateFiles.maxFiles)"
        case .tooLarge(let bytes):
            "The job state holds \(bytes) bytes, over the \(JobStateFiles.maxTotalBytes)-byte cap"
        case .notAFile(let path):
            "\(path) is not a regular file (a symlink, say), so the job state can't hold it"
        case .unsafePath(let path):
            "'\(path)' isn't a safe path inside the job state directory"
        case .linked(let path):
            "\(path) has another hard link, so the job state can't hold it"
        case .replaced:
            "The job state directory isn't the one Crow made for this run"
        }
    }
}

/// A run's state directory as `[relative path: contents]`, kept within caps a
/// shared git repo can carry on every edit.
public enum JobStateFiles {
    /// The largest one file may be: 1 MiB.
    public static let maxFileBytes = 1 << 20
    /// The most the whole state may hold: 4 MiB.
    public static let maxTotalBytes = 4 << 20
    /// The most files it may hold.
    public static let maxFiles = 200
    /// Left out of a save: Finder litter, never a loop's state.
    static let ignoredNames: Set<String> = [".DS_Store"]

    /// Every regular file under `directory`, by its path relative to it
    /// (`/`-separated). A missing directory reads as empty; empty
    /// subdirectories aren't kept.
    ///
    /// - Throws: `JobStateError` for a symlink or other non-file, or when the
    ///   files break a cap.
    public static func read(directory: URL) throws -> [String: Data] {
        // The directory's own name is opened without following a link, and
        // so is everything in it (`JobStateDirectory.readTree`).
        let parent = open(directory.deletingLastPathComponent().path, O_RDONLY | O_DIRECTORY | O_CLOEXEC)
        guard parent >= 0 else {
            if errno == ENOENT { return [:] }
            throw JobStateError.notAFile(directory.deletingLastPathComponent().path)
        }
        defer { close(parent) }
        let fd = openat(parent, directory.lastPathComponent, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard fd >= 0 else {
            if errno == ENOENT { return [:] }
            throw JobStateError.notAFile(directory.path)
        }
        defer { close(fd) }
        return try JobStateDirectory.readTree(fd)
    }

    /// Replace `directory` with exactly `files`. The directory and its
    /// subdirectories are private to the operator (0700).
    ///
    /// - Throws: `JobStateError` when a path is unsafe or a cap is broken,
    ///   before anything on disk changes.
    public static func write(_ files: [String: Data], to directory: URL) throws {
        try validate(files)
        let fm = FileManager.default
        let privateDir: [FileAttributeKey: Any] = [.posixPermissions: 0o700]
        if fm.fileExists(atPath: directory.path) { try fm.removeItem(at: directory) }
        try fm.createDirectory(at: directory, withIntermediateDirectories: true, attributes: privateDir)
        for path in files.keys.sorted() {
            let url = directory.appendingPathComponent(path)
            try fm.createDirectory(
                at: url.deletingLastPathComponent(), withIntermediateDirectories: true, attributes: privateDir)
            try files[path]?.write(to: url)
        }
    }

    /// Check every path and cap.
    public static func validate(_ files: [String: Data]) throws {
        guard files.count <= maxFiles else { throw JobStateError.tooManyFiles(files.count) }
        var total = 0
        for (path, data) in files {
            guard isSafePath(path) else { throw JobStateError.unsafePath(path) }
            guard data.count <= maxFileBytes else { throw JobStateError.fileTooLarge(path: path, bytes: data.count) }
            total += data.count
        }
        guard total <= maxTotalBytes else { throw JobStateError.tooLarge(bytes: total) }
    }

    /// A relative `/`-separated path that stays inside the directory: no
    /// leading `/`, no empty, `.` or `..` component, and no NUL.
    public static func isSafePath(_ path: String) -> Bool {
        guard !path.isEmpty, !path.hasPrefix("/"), !path.contains("\0") else { return false }
        return path.split(separator: "/", omittingEmptySubsequences: false).allSatisfy {
            !$0.isEmpty && $0 != "." && $0 != ".." && $0.utf8.count <= 255
        }
    }
}
