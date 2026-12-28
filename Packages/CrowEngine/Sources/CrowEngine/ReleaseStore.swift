import CrowCore
import CrowPersistence
import Foundation
#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif

/// The version URLs the operator allowed Crow to read for one repo, once, in
/// the web UI (crow#2016). Kept apart from the recipe, which an agent writes:
/// an address the recipe changes to isn't in here.
public struct ReleaseAllowedURLs: Codable, Equatable, Sendable {
    public struct Entry: Codable, Equatable, Sendable {
        public var url: String
        public var at: Date

        public init(url: String, at: Date) {
            self.url = url
            self.at = at
        }
    }

    public static let currentSchema = 1

    public var schema: Int
    public var repo: String
    public var urls: [Entry]

    public init(repo: String) {
        schema = Self.currentSchema
        self.repo = repo
        urls = []
    }
}

/// The release records and recipes, in `releases/` under Application Support
/// (crow#2015, ADR 0046):
///
///     releases/records/acme/api/v0.6.0.json    one release
///     releases/recipes/acme/api.json           one repo's recipe, every version
///     releases/urls/acme/api.json              the version URLs the operator allowed
///
/// Not in the development root: a sandboxed agent can write there, and these
/// files say what the operator approved and what was already done.
///
/// One file each, so one that can't be read costs no other. It is moved aside
/// to `….json.corrupt` and stays reported: every read and write of that
/// release then fails with where the file is, until a person repairs it or
/// deletes it. Read as empty, it would forget a tag that was already pushed.
///
/// Thread-safe within one instance, which `crowd` shares: ``transaction(_:)``
/// holds the lock over a whole read-modify-write.
public final class ReleaseStore: @unchecked Sendable {
    public static let folder = "releases"
    public static let corruptExtension = "corrupt"

    /// `~/Library/Application Support/crow/releases`, or a per-process scratch
    /// folder under a test runner (ADR 0012).
    public static var defaultDirectory: URL {
        let base = TestProcess.isRunning ? TestProcess.scratchDirectory("appsupport") : AppSupportDirectory.url
        return base.appendingPathComponent(folder, isDirectory: true)
    }

    /// A file that was moved aside, or can't be opened.
    public struct Unreadable: Equatable, Sendable {
        public enum What: String, Sendable { case record, recipe, urls }
        public var what: What
        /// `owner/name@version`, or the `owner/name` of a recipe or a list of URLs.
        public var name: String
        public var reason: String
    }

    public let directory: URL
    private let lock = NSLock()
    private let log: @Sendable (String) -> Void
    /// Called after each write, with the lock held: hand off, don't read.
    private let changed: @Sendable () -> Void
    /// Goes up with each write and each file moved aside.
    private var writes = 0

    public init(
        directory: URL = ReleaseStore.defaultDirectory, log: @escaping @Sendable (String) -> Void = { CrowLog.info($0) },
        changed: @escaping @Sendable () -> Void = {}
    ) {
        self.directory = directory
        self.log = log
        self.changed = changed
    }

    /// Whether something was written since an earlier count.
    var writeCount: Int { lock.withLock { writes } }

    private func wrote() {
        writes += 1
        changed()
    }

    public func recordURL(_ id: ReleaseID) -> URL {
        directory.appendingPathComponent("records/\(id.repo)/\(id.version).json")
    }

    public func recipeURL(_ repo: String) -> URL {
        directory.appendingPathComponent("recipes/\(repo).json")
    }

    public func allowedURLsURL(_ repo: String) -> URL {
        directory.appendingPathComponent("urls/\(repo).json")
    }

    /// Runs `body` with the store locked, so nothing changes between what it
    /// reads and what it saves. Don't call the store from inside it.
    public func transaction<T>(_ body: (Transaction) throws -> T) rethrows -> T {
        lock.lock()
        defer { lock.unlock() }
        return try body(Transaction(store: self))
    }

    /// The reads and writes, for the length of one ``transaction(_:)``.
    public struct Transaction {
        fileprivate let store: ReleaseStore

        /// The release, or nil when there is none. Throws when its file can't
        /// be read.
        public func record(_ id: ReleaseID) throws -> ReleaseRecord? {
            let found = try store.read(
                ReleaseRecord.self, at: store.recordURL(id), name: "\(id)", schema: ReleaseRecord.currentSchema,
                belongs: { $0.id.lowercased() == id.description.lowercased() })
            // On a disk that ignores case, V1 and v1 are one file but two tags.
            if let found, found.id != id.description {
                throw ReleaseError("there is already a release \(found.id), whose version differs from \(id) only in case")
            }
            return found
        }

        public func save(_ record: ReleaseRecord) throws {
            let id = try ReleaseID(repo: record.repo, version: record.version)
            _ = try self.record(id)
            var record = record
            record.schema = record.neededSchema
            try store.write(record, to: store.recordURL(id))
        }

        public func recipe(_ repo: String) throws -> ReleaseRecipeHistory? {
            try store.read(
                ReleaseRecipeHistory.self, at: store.recipeURL(repo), name: "the recipe of \(repo)",
                schema: ReleaseRecipeHistory.currentSchema, belongs: { $0.repo == repo && !$0.versions.isEmpty })
        }

        public func save(_ history: ReleaseRecipeHistory) throws {
            _ = try recipe(history.repo)
            try store.write(history, to: store.recipeURL(history.repo))
        }

        /// The version URLs Crow may read for `repo`. Throws when the file can't
        /// be read, and a list that can't be read allows nothing.
        public func allowedURLs(_ repo: String) throws -> ReleaseAllowedURLs {
            try store.read(
                ReleaseAllowedURLs.self, at: store.allowedURLsURL(repo), name: "the allowed URLs of \(repo)",
                schema: ReleaseAllowedURLs.currentSchema, belongs: { $0.repo == repo }) ?? ReleaseAllowedURLs(repo: repo)
        }

        public func save(_ allowed: ReleaseAllowedURLs) throws {
            _ = try allowedURLs(allowed.repo)
            try store.write(allowed, to: store.allowedURLsURL(allowed.repo))
        }

        /// The repos with a list of allowed URLs.
        public func reposWithAllowedURLs() -> [String] {
            store.names(in: "urls").flatMap { owner in store.jsonNames(in: "urls/\(owner)").map { "\(owner)/\($0)" } }
        }

        /// Every release, newest first, and the files that can't be read.
        public func records() -> (records: [ReleaseRecord], unreadable: [Unreadable]) {
            var records: [ReleaseRecord] = []
            var unreadable: [Unreadable] = []
            for owner in store.names(in: "records") {
                for name in store.names(in: "records/\(owner)") {
                    for version in store.jsonNames(in: "records/\(owner)/\(name)") {
                        do {
                            let id = try ReleaseID(repo: "\(owner)/\(name)", version: version)
                            if let record = try record(id) { records.append(record) }
                        } catch {
                            unreadable.append(.init(
                                what: .record, name: "\(owner)/\(name)@\(version)", reason: error.localizedDescription))
                        }
                    }
                }
            }
            records.sort { ($0.createdAt, $0.id) > ($1.createdAt, $1.id) }
            return (records, unreadable)
        }

        /// Every repo's recipe, and the files that can't be read.
        public func recipes() -> (recipes: [ReleaseRecipeHistory], unreadable: [Unreadable]) {
            var recipes: [ReleaseRecipeHistory] = []
            var unreadable: [Unreadable] = []
            for owner in store.names(in: "recipes") {
                for name in store.jsonNames(in: "recipes/\(owner)") {
                    let repo = "\(owner)/\(name)"
                    do {
                        if let recipe = try recipe(try ReleaseID.validatedRepo(repo)) { recipes.append(recipe) }
                    } catch {
                        unreadable.append(.init(what: .recipe, name: repo, reason: error.localizedDescription))
                    }
                }
            }
            return (recipes, unreadable)
        }
    }

    // MARK: - Files

    /// Names with a leading dot too: a repo can be called `.github`.
    private func names(in path: String) -> [String] {
        let url = directory.appendingPathComponent(path)
        return ((try? FileManager.default.contentsOfDirectory(atPath: url.path)) ?? []).sorted()
    }

    /// The names of the `.json` files in a folder, those moved aside too. A
    /// temp file ends in `.tmp`, so it is none of them.
    private func jsonNames(in path: String) -> [String] {
        Set(names(in: path).compactMap { file -> String? in
            for suffix in [".json", ".json.\(Self.corruptExtension)"] where file.hasSuffix(suffix) {
                return String(file.dropLast(suffix.count))
            }
            return nil
        }).sorted()
    }

    private struct Schema: Decodable { var schema: Int }

    private func read<T: Decodable>(
        _ type: T.Type, at url: URL, name: String, schema: Int, belongs: (T) -> Bool
    ) throws -> T? {
        let aside = url.appendingPathExtension(Self.corruptExtension)
        if FileManager.default.fileExists(atPath: aside.path) { throw Self.asideError(name, aside) }
        let data: Data
        do {
            data = try Data(contentsOf: url)
        } catch let error as CocoaError where error.code == .fileReadNoSuchFile || error.code == .fileNoSuchFile {
            return nil
        } catch {
            // Not damaged, only closed to us: leave it where it is.
            throw ReleaseError("\(name) can't be opened (\(url.path)): \(error.localizedDescription)")
        }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        if let found = try? decoder.decode(Schema.self, from: data), found.schema > schema {
            throw ReleaseError("\(name) was written by a newer Crow (\(url.path)): update this one to read it")
        }
        let reason: String
        do {
            let value = try decoder.decode(type, from: data)
            if belongs(value) { return value }
            reason = "it holds something else"
        } catch {
            reason = Self.text(error)
        }
        do {
            try FileManager.default.moveItem(at: url, to: aside)
        } catch {
            throw ReleaseError(
                "\(name) can't be read (\(reason)), and \(url.path) couldn't be moved aside: \(error.localizedDescription)")
        }
        log("[release] \(name) can't be read (\(reason)); moved to \(aside.path)")
        wrote()
        throw Self.asideError(name, aside)
    }

    private static func asideError(_ name: String, _ aside: URL) -> ReleaseError {
        ReleaseError(
            "\(name) couldn't be read, so its file was moved to \(aside.path). Repair it and take off "
                + ".\(corruptExtension), or delete it to start over. Crow won't start over by itself")
    }

    private static func text(_ error: Error) -> String {
        switch error {
        case DecodingError.keyNotFound(let key, _): "\(key.stringValue) is missing"
        case DecodingError.typeMismatch(_, let context), DecodingError.valueNotFound(_, let context),
             DecodingError.dataCorrupted(let context):
            context.codingPath.isEmpty
                ? context.debugDescription
                : "\(context.codingPath.map(\.stringValue).joined(separator: ".")): \(context.debugDescription)"
        default: error.localizedDescription
        }
    }

    /// Through a temp file that `open(2)` creates 0600, then a rename: a
    /// reader sees the old file or the new one, and other users see neither.
    /// It is on the disk before the rename, so a power cut can't leave a file
    /// that lost what it said.
    private func write<T: Encodable>(_ value: T, to url: URL) throws {
        let fm = FileManager.default
        let folder = url.deletingLastPathComponent()
        try fm.createDirectory(at: folder, withIntermediateDirectories: true)
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        let data = try encoder.encode(value)
        let temp = folder.appendingPathComponent(
            ".\(url.lastPathComponent).\(ProcessInfo.processInfo.processIdentifier).tmp")
        try? fm.removeItem(at: temp)
        let fd = open(temp.path, O_WRONLY | O_CREAT | O_EXCL, 0o600)
        guard fd >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        do {
            try handle.write(contentsOf: data)
            guard Self.flush(fd) else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
            try handle.close()
        } catch {
            try? fm.removeItem(at: temp)
            throw error
        }
        guard rename(temp.path, url.path) == 0 else {
            let code = errno
            try? fm.removeItem(at: temp)
            throw POSIXError(POSIXErrorCode(rawValue: code) ?? .EIO)
        }
        wrote()
        // The rename itself. The new file is in place by now, so a file system
        // that can't flush a folder doesn't make this a failed write.
        let folderFD = open(folder.path, O_RDONLY)
        if folderFD >= 0 {
            _ = Self.flush(folderFD)
            close(folderFD)
        }
    }

    /// `fsync` on macOS leaves the data in the drive's cache; `F_FULLFSYNC`
    /// doesn't, where the file system has it.
    private static func flush(_ fd: Int32) -> Bool {
        #if canImport(Darwin)
        if fcntl(fd, F_FULLFSYNC) == 0 { return true }
        #endif
        return fsync(fd) == 0
    }
}
