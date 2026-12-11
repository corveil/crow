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

    /// Crow's record of a run's restore, beside its state directory: which
    /// job, and the version restored. It outlives crowd, so a run cut off by
    /// a restart is still saved (or reported unsaved) on the next start.
    public static func record(sessionID: UUID, devRoot: String) -> URL {
        managersRoot(devRoot: devRoot)
            .appendingPathComponent(sessionID.uuidString, isDirectory: true)
            .appendingPathComponent("job-state.run.json", isDirectory: false)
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

/// What Crow keeps beside a run's state directory until the run's state is
/// saved (`JobStatePaths.record`).
public struct JobStateRunRecord: Codable, Equatable, Sendable {
    public var jobID: UUID
    public var jobName: String
    /// The version restored; nil when the job had no state yet.
    public var version: String?
    public var restoredAt: Date

    public init(jobID: UUID, jobName: String, version: String?, restoredAt: Date) {
        self.jobID = jobID
        self.jobName = jobName
        self.version = version
        self.restoredAt = restoredAt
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
        let fm = FileManager.default
        var isDirectory: ObjCBool = false
        guard fm.fileExists(atPath: directory.path, isDirectory: &isDirectory) else { return [:] }
        guard isDirectory.boolValue else { throw JobStateError.notAFile(directory.path) }
        var files: [String: Data] = [:]
        var total = 0
        func walk(_ relative: String) throws {
            let absolute = relative.isEmpty ? directory.path : directory.appendingPathComponent(relative).path
            for name in try fm.contentsOfDirectory(atPath: absolute).sorted() where !ignoredNames.contains(name) {
                let child = relative.isEmpty ? name : relative + "/" + name
                let path = (absolute as NSString).appendingPathComponent(name)
                // Doesn't follow a symlink: a link reads as a link.
                let attributes = try fm.attributesOfItem(atPath: path)
                switch attributes[.type] as? FileAttributeType {
                case .typeDirectory?:
                    try walk(child)
                case .typeRegular?:
                    let size = (attributes[.size] as? NSNumber)?.intValue ?? 0
                    guard size <= maxFileBytes else { throw JobStateError.fileTooLarge(path: child, bytes: size) }
                    guard files.count < maxFiles else { throw JobStateError.tooManyFiles(files.count + 1) }
                    let data = try Data(contentsOf: URL(fileURLWithPath: path))
                    total += data.count
                    guard total <= maxTotalBytes else { throw JobStateError.tooLarge(bytes: total) }
                    files[child] = data
                default:
                    throw JobStateError.notAFile(child)
                }
            }
        }
        try walk("")
        // A file can grow between its size check and its read.
        try validate(files)
        return files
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
