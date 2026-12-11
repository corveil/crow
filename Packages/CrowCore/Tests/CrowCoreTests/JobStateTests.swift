import Foundation
import Testing
@testable import CrowCore

/// A shared fresh-Manager job's state directory (#1709): where it lives, the
/// environment its Manager gets, and the rules on what it may hold.
@Suite("Job state")
struct JobStateTests {
    private func tempDir(_ label: String) throws -> URL {
        let dir = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("crow-1709-\(label)-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    private func data(_ text: String) -> Data { Data(text.utf8) }

    // MARK: - Targets and refs

    @Test func onlyAJobForAnExistingManagerCantBeShared() {
        #expect(JobTarget.repo.canBeShared)
        #expect(JobTarget.newManager.canBeShared)
        #expect(!JobTarget.manager(sessionID: UUID()).canBeShared)
    }

    @Test func theStateRefIsTheJobsLowerCaseID() {
        let id = UUID()
        #expect(SharedJobRefs.state(jobID: id) == "refs/crow/state/" + id.uuidString.lowercased())
        #expect(SharedJobRefs.state(jobID: id).hasPrefix(SharedJobRefs.statePrefix))
        #expect(SharedJobRefs.mirror(of: SharedJobRefs.state(jobID: id))
            == "refs/crow-remote/state/" + id.uuidString.lowercased())
    }

    // MARK: - Paths and environment

    @Test func theEnvironmentNamesTheDirectoryOnlyWhileItExists() throws {
        let devRoot = try tempDir("env")
        defer { try? FileManager.default.removeItem(at: devRoot) }
        let session = UUID()
        #expect(JobStatePaths.environment(sessionID: session, devRoot: devRoot.path).isEmpty)

        let dir = JobStatePaths.dir(sessionID: session, devRoot: devRoot.path)
        try JobStateFiles.write([:], to: dir)
        #expect(JobStatePaths.environment(sessionID: session, devRoot: devRoot.path)
            == ["CROW_JOB_STATE_DIR": dir.path])
        // No dev root configured: never set.
        #expect(JobStatePaths.environment(sessionID: session, devRoot: nil).isEmpty)

        // A file in its place isn't a state directory.
        try FileManager.default.removeItem(at: dir)
        try data("x").write(to: dir)
        #expect(JobStatePaths.environment(sessionID: session, devRoot: devRoot.path).isEmpty)
    }

    /// In the fresh Manager's own folder, `{devRoot}/.crow/managers/<id>/`.
    @Test func theDirectoryIsInTheManagersOwnFolder() {
        let session = UUID()
        let folder = "/dev/root/.crow/managers/\(session.uuidString)"
        #expect(JobStatePaths.dir(sessionID: session, devRoot: "/dev/root").path == folder + "/job-state")
        #expect(JobStatePaths.managersRoot(devRoot: "/dev/root").path == "/dev/root/.crow/managers")
    }

    /// The record of a restore is named for the session, in whichever folder
    /// crowd keeps them: its own data folder, not the Manager's.
    @Test func theRunRecordRoundTrips() throws {
        let dir = try tempDir("record")
        defer { try? FileManager.default.removeItem(at: dir) }
        let session = UUID()
        let url = JobStateRunRecord.url(sessionID: session, in: dir)
        #expect(url.path == dir.appendingPathComponent(session.uuidString + ".json").path)
        let record = JobStateRunRecord(
            jobID: UUID(), jobName: "Backlog brief", version: "0123abcd",
            restoredAt: Date(timeIntervalSince1970: 1_765_000_000),
            directory: JobStateDirectoryIdentity(device: 16_777_231, inode: 1_234_567_890_123))
        try record.write(to: url)
        #expect(try JobStateRunRecord.load(from: url) == record)

        let first = JobStateRunRecord(
            jobID: UUID(), jobName: "x", version: nil,
            restoredAt: record.restoredAt, directory: record.directory)
        try first.write(to: url)
        #expect(try JobStateRunRecord.load(from: url).version == nil)
    }

    // MARK: - Reading and writing

    @Test func writeThenReadRoundTripsNestedFiles() throws {
        let root = try tempDir("round-trip")
        defer { try? FileManager.default.removeItem(at: root) }
        let dir = root.appendingPathComponent("run")
        let files: [String: Data] = [
            "backlog-brief/crow/artifact-url": data("https://claude.ai/artifact/1\n"),
            "backlog-brief/crow/rounds/r1/cards.json": data("[]"),
            "empty": Data(),
            "binary": Data([0, 1, 254, 255]),
        ]
        try JobStateFiles.write(files, to: dir)
        #expect(try JobStateFiles.read(directory: dir) == files)

        // The directory is the operator's alone.
        let mode = try FileManager.default.attributesOfItem(atPath: dir.path)[.posixPermissions] as? NSNumber
        #expect(mode?.intValue == 0o700)
    }

    @Test func writeReplacesWhatWasThere() throws {
        let root = try tempDir("replace")
        defer { try? FileManager.default.removeItem(at: root) }
        let dir = root.appendingPathComponent("run")
        try JobStateFiles.write(["old": data("1"), "keep": data("1")], to: dir)
        try JobStateFiles.write(["keep": data("2")], to: dir)
        #expect(try JobStateFiles.read(directory: dir) == ["keep": data("2")])
    }

    @Test func aMissingDirectoryReadsAsEmptyAndEmptyFoldersAndFinderLitterAreLeftOut() throws {
        let root = try tempDir("missing")
        defer { try? FileManager.default.removeItem(at: root) }
        #expect(try JobStateFiles.read(directory: root.appendingPathComponent("nope")) == [:])

        try FileManager.default.createDirectory(
            at: root.appendingPathComponent("a/b"), withIntermediateDirectories: true)
        try data("x").write(to: root.appendingPathComponent(".DS_Store"))
        try data("x").write(to: root.appendingPathComponent("a/.DS_Store"))
        try data("y").write(to: root.appendingPathComponent("a/kept"))
        #expect(try JobStateFiles.read(directory: root) == ["a/kept": data("y")])
    }

    @Test func aSymlinkIsRefusedNotFollowed() throws {
        let root = try tempDir("symlink")
        defer { try? FileManager.default.removeItem(at: root) }
        let outside = root.appendingPathComponent("secret")
        try data("not the job's").write(to: outside)
        let dir = root.appendingPathComponent("run")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(
            at: dir.appendingPathComponent("link"), withDestinationURL: outside)
        #expect(throws: JobStateError.notAFile("link")) {
            try JobStateFiles.read(directory: dir)
        }

        // A linked directory too.
        try FileManager.default.removeItem(at: dir.appendingPathComponent("link"))
        try FileManager.default.createDirectory(
            at: dir.appendingPathComponent("sub"), withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(
            at: dir.appendingPathComponent("sub/up"), withDestinationURL: root)
        #expect(throws: JobStateError.notAFile("sub/up")) {
            try JobStateFiles.read(directory: dir)
        }
    }

    /// The directory itself is opened without following a link, too.
    @Test func aSymlinkedDirectoryIsRefused() throws {
        let root = try tempDir("symlinked-dir")
        defer { try? FileManager.default.removeItem(at: root) }
        let elsewhere = root.appendingPathComponent("elsewhere")
        try JobStateFiles.write(["secret": data("not the job's")], to: elsewhere)
        let dir = root.appendingPathComponent("run")
        try FileManager.default.createSymbolicLink(at: dir, withDestinationURL: elsewhere)
        #expect(throws: JobStateError.notAFile(dir.path)) {
            try JobStateFiles.read(directory: dir)
        }
    }

    @Test func aHardLinkedFileIsRefused() throws {
        let root = try tempDir("hard-link")
        defer { try? FileManager.default.removeItem(at: root) }
        let outside = root.appendingPathComponent("secret")
        try data("not the job's").write(to: outside)
        let dir = root.appendingPathComponent("run")
        try JobStateFiles.write(["kept": data("1")], to: dir)
        try FileManager.default.linkItem(at: outside, to: dir.appendingPathComponent("rounds-link"))
        #expect(throws: JobStateError.linked("rounds-link")) {
            try JobStateFiles.read(directory: dir)
        }
    }

    @Test func readEnforcesTheCaps() throws {
        let root = try tempDir("caps")
        defer { try? FileManager.default.removeItem(at: root) }
        let big = root.appendingPathComponent("big")
        try FileManager.default.createDirectory(at: big, withIntermediateDirectories: true)
        try Data(count: JobStateFiles.maxFileBytes + 1).write(to: big.appendingPathComponent("f"))
        #expect(throws: JobStateError.fileTooLarge(path: "f", bytes: JobStateFiles.maxFileBytes + 1)) {
            try JobStateFiles.read(directory: big)
        }

        let many = root.appendingPathComponent("many")
        try FileManager.default.createDirectory(at: many, withIntermediateDirectories: true)
        for n in 0...JobStateFiles.maxFiles {
            try Data().write(to: many.appendingPathComponent(String(format: "f%03d", n)))
        }
        #expect(throws: JobStateError.tooManyFiles(JobStateFiles.maxFiles + 1)) {
            try JobStateFiles.read(directory: many)
        }

        let heavy = root.appendingPathComponent("heavy")
        try FileManager.default.createDirectory(at: heavy, withIntermediateDirectories: true)
        let quarter = JobStateFiles.maxTotalBytes / 4
        for n in 0..<5 {
            try Data(count: min(quarter, JobStateFiles.maxFileBytes)).write(to: heavy.appendingPathComponent("f\(n)"))
        }
        #expect(throws: JobStateError.tooLarge(bytes: 5 * min(quarter, JobStateFiles.maxFileBytes))) {
            try JobStateFiles.read(directory: heavy)
        }
    }

    @Test func writeRefusesUnsafePathsAndBrokenCapsBeforeTouchingTheDirectory() throws {
        let root = try tempDir("unsafe")
        defer { try? FileManager.default.removeItem(at: root) }
        let dir = root.appendingPathComponent("run")
        try JobStateFiles.write(["kept": data("1")], to: dir)

        for path in ["../escape", "/abs", "a/../b", "a//b", "./a", "a/", "", "nul\0"] {
            #expect(throws: JobStateError.unsafePath(path)) {
                try JobStateFiles.write([path: data("x")], to: dir)
            }
        }
        #expect(throws: JobStateError.fileTooLarge(path: "big", bytes: JobStateFiles.maxFileBytes + 1)) {
            try JobStateFiles.write(["big": Data(count: JobStateFiles.maxFileBytes + 1)], to: dir)
        }
        // Nothing was removed by the refused writes.
        #expect(try JobStateFiles.read(directory: dir) == ["kept": data("1")])
        #expect(!FileManager.default.fileExists(atPath: root.appendingPathComponent("escape").path))
    }

    // MARK: - The run's directory, as crowd makes and reads it

    private let files: [String: Data] = [
        "backlog-brief/crow/artifact-url": Data("https://claude.ai/artifact/1\n".utf8),
        "backlog-brief/crow/rounds/r1/cards.json": Data("[]".utf8),
    ]

    @Test func createThenReadRoundTripsAndTheDirectoryIsPrivate() throws {
        let devRoot = try tempDir("dir-round-trip")
        defer { try? FileManager.default.removeItem(at: devRoot) }
        let session = UUID()
        let made = try JobStateDirectory.create(sessionID: session, devRoot: devRoot.path, files: files)
        #expect(try JobStateDirectory.read(sessionID: session, devRoot: devRoot.path, made: made) == files)

        let dir = JobStatePaths.dir(sessionID: session, devRoot: devRoot.path)
        for url in [dir, dir.deletingLastPathComponent()] {
            let mode = try FileManager.default.attributesOfItem(atPath: url.path)[.posixPermissions] as? NSNumber
            #expect(mode?.intValue == 0o700, "\(url.lastPathComponent)")
        }

        // Making it again empties it first.
        let again = try JobStateDirectory.create(sessionID: session, devRoot: devRoot.path, files: ["only": data("1")])
        #expect(try JobStateDirectory.read(sessionID: session, devRoot: devRoot.path, made: again) == ["only": data("1")])
    }

    @Test func aMissingDirectoryReadsAsNil() throws {
        let devRoot = try tempDir("dir-missing")
        defer { try? FileManager.default.removeItem(at: devRoot) }
        let session = UUID()
        #expect(try JobStateDirectory.read(sessionID: session, devRoot: devRoot.path, expecting: nil) == nil)
        let made = try JobStateDirectory.create(sessionID: session, devRoot: devRoot.path, files: files)
        JobStateDirectory.remove(sessionID: session, devRoot: devRoot.path)
        #expect(try JobStateDirectory.read(sessionID: session, devRoot: devRoot.path, made: made) == nil)
        #expect(FileManager.default.fileExists(atPath: JobStatePaths.dir(sessionID: session, devRoot: devRoot.path)
            .deletingLastPathComponent().path), "the Manager's own folder stays")
    }

    /// R1: the agent swaps `job-state` for a link to somewhere else. crowd
    /// refuses it, and never reads what it points at.
    @Test func aStateDirectoryReplacedByASymlinkIsRefused() throws {
        let devRoot = try tempDir("dir-symlink")
        defer { try? FileManager.default.removeItem(at: devRoot) }
        let session = UUID()
        let made = try JobStateDirectory.create(sessionID: session, devRoot: devRoot.path, files: files)
        let elsewhere = devRoot.appendingPathComponent("elsewhere")
        try JobStateFiles.write(["secret": data("not the job's")], to: elsewhere)
        let dir = JobStatePaths.dir(sessionID: session, devRoot: devRoot.path)
        try FileManager.default.removeItem(at: dir)
        try FileManager.default.createSymbolicLink(at: dir, withDestinationURL: elsewhere)

        #expect(throws: JobStateError.notAFile("job-state")) {
            try JobStateDirectory.read(sessionID: session, devRoot: devRoot.path, made: made)
        }
        // Even with no identity to check, the link isn't followed.
        #expect(throws: JobStateError.notAFile("job-state")) {
            try JobStateDirectory.read(sessionID: session, devRoot: devRoot.path, expecting: nil)
        }

        // Removing it unlinks the link and leaves its target alone.
        JobStateDirectory.remove(sessionID: session, devRoot: devRoot.path)
        #expect((try? FileManager.default.destinationOfSymbolicLink(atPath: dir.path)) == nil)
        #expect(try JobStateFiles.read(directory: elsewhere) == ["secret": data("not the job's")])
    }

    /// A link higher up, at the Manager's folder or `managers`, is refused
    /// the same way, by `create` as well as `read`.
    @Test func aSymlinkAboveTheDirectoryIsRefused() throws {
        let devRoot = try tempDir("dir-symlink-above")
        defer { try? FileManager.default.removeItem(at: devRoot) }
        let session = UUID()
        let made = try JobStateDirectory.create(sessionID: session, devRoot: devRoot.path, files: files)
        let managerFolder = JobStatePaths.dir(sessionID: session, devRoot: devRoot.path).deletingLastPathComponent()
        let moved = devRoot.appendingPathComponent("moved")
        try FileManager.default.moveItem(at: managerFolder, to: moved)
        try FileManager.default.createSymbolicLink(at: managerFolder, withDestinationURL: moved)
        #expect(throws: JobStateError.notAFile(".crow/managers/\(session.uuidString)")) {
            try JobStateDirectory.read(sessionID: session, devRoot: devRoot.path, made: made)
        }
        #expect(throws: JobStateError.notAFile(".crow/managers/\(session.uuidString)")) {
            try JobStateDirectory.create(sessionID: session, devRoot: devRoot.path, files: files)
        }
        // `remove` leaves the link's target alone.
        JobStateDirectory.remove(sessionID: session, devRoot: devRoot.path)
        #expect(try JobStateFiles.read(directory: moved.appendingPathComponent("job-state")) == files)

        let other = UUID()
        let managers = JobStatePaths.managersRoot(devRoot: devRoot.path)
        try FileManager.default.removeItem(at: managers)
        try FileManager.default.createSymbolicLink(at: managers, withDestinationURL: moved)
        #expect(throws: JobStateError.notAFile(".crow/managers")) {
            try JobStateDirectory.create(sessionID: other, devRoot: devRoot.path, files: files)
        }
        #expect(!FileManager.default.fileExists(atPath: moved.appendingPathComponent(other.uuidString).path))
    }

    /// A directory the agent removed and made again, or moved in from
    /// elsewhere, isn't the one crowd made. The handle holds crowd's open,
    /// so the new one can't get its inode, even on a filesystem that hands a
    /// freed inode number out again at once (ext4, in the Linux CI lane).
    @Test func aRecreatedDirectoryIsRefused() throws {
        let devRoot = try tempDir("dir-replaced")
        defer { try? FileManager.default.removeItem(at: devRoot) }
        let session = UUID()
        let made = try JobStateDirectory.create(sessionID: session, devRoot: devRoot.path, files: files)
        let dir = JobStatePaths.dir(sessionID: session, devRoot: devRoot.path)
        try FileManager.default.removeItem(at: dir)
        try JobStateFiles.write(["artifact-url": data("https://claude.ai/artifact/other\n")], to: dir)
        #expect(throws: JobStateError.replaced) {
            try JobStateDirectory.read(sessionID: session, devRoot: devRoot.path, made: made)
        }
    }

    /// R1: a hard link reads as a plain file, so the link count gives it away.
    @Test func aHardLinkInTheDirectoryIsRefused() throws {
        let devRoot = try tempDir("dir-hard-link")
        defer { try? FileManager.default.removeItem(at: devRoot) }
        let session = UUID()
        let made = try JobStateDirectory.create(sessionID: session, devRoot: devRoot.path, files: files)
        let outside = devRoot.appendingPathComponent("secret")
        try data("not the job's").write(to: outside)
        let dir = JobStatePaths.dir(sessionID: session, devRoot: devRoot.path)
        try FileManager.default.linkItem(
            at: outside, to: dir.appendingPathComponent("backlog-brief/crow/config.json"))
        #expect(throws: JobStateError.linked("backlog-brief/crow/config.json")) {
            try JobStateDirectory.read(sessionID: session, devRoot: devRoot.path, made: made)
        }
    }

    @Test func createRefusesBadFilesBeforeMakingAnything() throws {
        let devRoot = try tempDir("dir-unsafe")
        defer { try? FileManager.default.removeItem(at: devRoot) }
        #expect(throws: JobStateError.unsafePath("../escape")) {
            try JobStateDirectory.create(sessionID: UUID(), devRoot: devRoot.path, files: ["../escape": data("x")])
        }
        #expect(!FileManager.default.fileExists(atPath: JobStatePaths.managersRoot(devRoot: devRoot.path).path))
    }

    @Test func safePaths() {
        for path in ["a", "a/b/c.json", ".hidden", "a..b", "rounds/r-1_2/cards.json"] {
            #expect(JobStateFiles.isSafePath(path), "\(path)")
        }
        #expect(!JobStateFiles.isSafePath(String(repeating: "x", count: 256)))
    }
}
