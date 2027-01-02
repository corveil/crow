import CrowCore
import Foundation

/// The files of Crow's updates: `update/` in the app-support folder.
///
/// ```
/// record.json            the update under way, or the last one
/// active.json            the build that runs, and the one before it
/// builds/<name>/         crowd, crow and their resource bundles
/// snapshots/<id>/before  the state when that update began
/// snapshots/<id>/migrated  the same state as the new build reads it
/// trial/                 what a build on trial tells the supervisor
/// source/                the clone new versions are built in
/// build.log              the last build's output
/// ```
public struct UpdateFolder: Sendable {
    public let root: URL

    public init(root: URL) { self.root = root }

    /// Beside `store.json`. A test process gets a scratch folder (ADR 0012).
    public static var live: UpdateFolder {
        if TestProcess.isRunning { return UpdateFolder(root: TestProcess.scratchDirectory("update")) }
        let support = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first!
        return UpdateFolder(root: support.appendingPathComponent("crow/update", isDirectory: true))
    }

    public var recordURL: URL { root.appendingPathComponent("record.json") }
    public var activeURL: URL { root.appendingPathComponent("active.json") }
    public var builds: URL { root.appendingPathComponent("builds", isDirectory: true) }
    public var snapshots: URL { root.appendingPathComponent("snapshots", isDirectory: true) }
    public var trial: URL { root.appendingPathComponent("trial", isDirectory: true) }
    public var source: URL { root.appendingPathComponent("source", isDirectory: true) }
    public var buildLog: URL { root.appendingPathComponent("build.log") }

    public func snapshot(_ id: String) -> URL { snapshots.appendingPathComponent(id, isDirectory: true) }

    public func record() -> UpdateRecord? { read(recordURL) }
    public func active() -> ActiveBuild? { read(activeURL) }

    public func save(_ record: UpdateRecord) throws { try write(record, to: recordURL) }
    public func save(_ active: ActiveBuild) throws { try write(active, to: activeURL) }

    /// Saves `record` in `phase`.
    public func advance(_ record: inout UpdateRecord, to phase: UpdateRecord.Phase, reason: String? = nil) throws {
        record.phase = phase
        record.updatedAt = Date()
        if let reason { record.reason = reason }
        try save(record)
    }

    // MARK: - Going back by hand

    /// The record of a rollback to the build before the active one.
    public func rollbackRecord() throws -> UpdateRecord {
        guard let active = active() else { throw UpdateError("This Crow wasn't updated, so there is no build to go back to.") }
        guard let previous = active.previous else {
            throw UpdateError("No build before \(active.build.sha) is kept, so there is none to go back to.")
        }
        guard FileManager.default.isExecutableFile(atPath: previous.build.crowdPath) else {
            throw UpdateError("The build before this one is gone from \(previous.build.directory).")
        }
        return UpdateRecord(
            kind: .rollback, phase: .stopping, from: active.build, to: previous.build, base: active.base,
            state: active.state, undoes: previous.snapshotID)
    }

    // MARK: - What a build on trial says

    public struct TrialReport: Codable, Sendable, Equatable {
        public var id: String
        public var sha: String
        /// Set when the build found that it can't run on this state.
        public var problem: String?

        public init(id: String, sha: String, problem: String? = nil) {
            self.id = id
            self.sha = sha
            self.problem = problem
        }
    }

    public var trialReportURL: URL { trial.appendingPathComponent("report.json") }
    public func save(_ report: TrialReport) throws { try write(report, to: trialReportURL) }
    public func trialReport() -> TrialReport? { read(trialReportURL) }

    // MARK: - Files

    private func read<T: Decodable>(_ url: URL) -> T? {
        guard let data = try? Data(contentsOf: url) else { return nil }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return try? decoder.decode(T.self, from: data)
    }

    private func write<T: Encodable>(_ value: T, to url: URL) throws {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        // Snapshots hold config.json, so nobody else may read in here.
        try FileManager.default.createDirectory(
            at: url.deletingLastPathComponent(), withIntermediateDirectories: true,
            attributes: [.posixPermissions: 0o700])
        try encoder.encode(value).write(to: url, options: .atomic)
    }

    // MARK: - Builds

    /// The build in `directory`, from the `version.json` in its web bundle.
    /// Throws when it isn't a whole build, or one that can't be tried and
    /// rolled back.
    public static func inspect(_ directory: String) throws -> StagedBuild {
        for name in ["crowd", "crow"] where !FileManager.default.isExecutableFile(atPath: directory + "/" + name) {
            throw UpdateError("\(directory) has no \(name), so it isn't a whole build.")
        }
        guard let stamp = stamp(in: directory) else {
            throw UpdateError("The build in \(directory) doesn't say which version it is.")
        }
        guard let level = stamp.updateProtocol, level >= Self.updateProtocol else {
            throw UpdateError("Crow \(stamp.info.gitSha) is older than safe updates, so it can't be tried and rolled back.")
        }
        return StagedBuild(directory: directory, info: stamp.info)
    }

    /// What `scripts/generate-build-info.sh` stamps as `updateProtocol`: this
    /// build knows a trial, and how to check state for a rollback.
    public static let updateProtocol = 1

    private struct Stamp: Decodable {
        var info: BuildInfo
        var updateProtocol: Int?
        enum CodingKeys: String, CodingKey { case updateProtocol }
        init(from decoder: Decoder) throws {
            info = try BuildInfo(from: decoder)
            updateProtocol = try decoder.container(keyedBy: CodingKeys.self).decodeIfPresent(Int.self, forKey: .updateProtocol)
        }
    }

    private static func stamp(in directory: String) -> Stamp? {
        // SwiftPM's layouts: a folder on macOS debug builds, Contents/Resources
        // in signed ones, `.resources` on Linux.
        for path in ["CrowDaemon_CrowDaemon.bundle/web", "CrowDaemon_CrowDaemon.bundle/Contents/Resources/web",
                     "CrowDaemon_CrowDaemon.resources/web"] {
            if let data = FileManager.default.contents(atPath: "\(directory)/\(path)/version.json"),
               let stamp = try? JSONDecoder().decode(Stamp.self, from: data) { return stamp }
        }
        return nil
    }

    /// Copies a build into `builds/`. On APFS the copy shares its blocks.
    public func keep(buildIn directory: String) throws -> StagedBuild {
        let found = try Self.inspect(directory)
        let files = FileManager.default
        try files.createDirectory(at: builds, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        let target = builds.appendingPathComponent("\(found.sha)-\(UUID().uuidString.prefix(8).lowercased())", isDirectory: true)
        let partial = target.appendingPathExtension("partial")
        defer { try? files.removeItem(at: partial) }
        try files.createDirectory(at: partial, withIntermediateDirectories: true)
        for name in try files.contentsOfDirectory(atPath: directory)
        where name == "crowd" || name == "crow" || name.hasSuffix(".bundle") || name.hasSuffix(".resources") {
            try files.copyItem(atPath: directory + "/" + name, toPath: partial.appendingPathComponent(name).path)
        }
        try files.moveItem(at: partial, to: target)
        return try Self.inspect(target.path)
    }

    /// Removes snapshots and builds nothing can go back to. The newest builds
    /// stay: a session started under one may still use its files.
    public func prune(keepingBuilds count: Int = 5) {
        let files = FileManager.default
        let active = active(), record = record()
        let snapshotIDs = Set([active?.previous?.snapshotID, record?.id, record?.undoes].compactMap { $0 })
        for name in (try? files.contentsOfDirectory(atPath: snapshots.path)) ?? [] where !snapshotIDs.contains(name) {
            try? files.removeItem(at: snapshots.appendingPathComponent(name))
        }
        let used = Set([active?.build, active?.previous?.build, record?.from, record?.to]
            .compactMap { $0.map { URL(fileURLWithPath: $0.directory).lastPathComponent } })
        let dated = ((try? files.contentsOfDirectory(
            at: builds, includingPropertiesForKeys: [.creationDateKey, .contentModificationDateKey])) ?? [])
            .map { url -> (URL, Date) in
                let values = try? url.resourceValues(forKeys: [.creationDateKey, .contentModificationDateKey])
                return (url, values?.contentModificationDate ?? .distantPast)
            }
            .sorted { $0.1 > $1.1 }
        for (url, _) in dated.dropFirst(count) where !used.contains(url.lastPathComponent) {
            try? files.removeItem(at: url)
        }
    }
}
