import Foundation
import Testing
@testable import CrowEngine

/// A review clone folder left without `.git` (crow#1863). Claude Code's
/// sandbox recreates `.claude/.cc-writes/` in the working directory of an
/// agent whose clone was removed under it, and `gh repo clone` then refused
/// that folder on every kickoff for the PR.
@Suite("Review clone leftover folder")
struct ReviewCloneLeftoverFolderTests {

    private static func makeTempDir() -> String {
        let dir = (NSTemporaryDirectory() as NSString)
            .appendingPathComponent("crow-leftover-\(UUID().uuidString)")
        try? FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
        return dir
    }

    private static func path(_ base: String, _ relative: String) -> String {
        (base as NSString).appendingPathComponent(relative)
    }

    /// The folder from the report: only an empty `.claude/.cc-writes/`. It is
    /// removed, so the clone can proceed.
    @Test func removesCCWritesOnlyFolder() throws {
        let base = Self.makeTempDir()
        defer { try? FileManager.default.removeItem(atPath: base) }
        let clone = Self.path(base, "corveil-pr-6165")
        try FileManager.default.createDirectory(
            atPath: Self.path(clone, ".claude/.cc-writes"), withIntermediateDirectories: true)

        try ReviewSessionController.clearLeftoverCloneFolder(clonePath: clone)

        #expect(!FileManager.default.fileExists(atPath: clone))
    }

    /// Files the sandbox wrote inside `.cc-writes/` and a Finder `.DS_Store`
    /// are leftovers too.
    @Test func removesCCWritesFilesAndDSStore() throws {
        let base = Self.makeTempDir()
        defer { try? FileManager.default.removeItem(atPath: base) }
        let clone = Self.path(base, "repo-pr-1")
        let writes = Self.path(clone, ".claude/.cc-writes/abc")
        try FileManager.default.createDirectory(atPath: writes, withIntermediateDirectories: true)
        try "x".write(toFile: Self.path(writes, "entry"), atomically: true, encoding: .utf8)
        try "x".write(toFile: Self.path(clone, ".DS_Store"), atomically: true, encoding: .utf8)

        try ReviewSessionController.clearLeftoverCloneFolder(clonePath: clone)

        #expect(!FileManager.default.fileExists(atPath: clone))
    }

    /// An empty folder is cleared as well (git would accept it, but nothing
    /// in it is worth keeping).
    @Test func removesEmptyFolder() throws {
        let base = Self.makeTempDir()
        defer { try? FileManager.default.removeItem(atPath: base) }
        let clone = Self.path(base, "repo-pr-2")
        try FileManager.default.createDirectory(atPath: clone, withIntermediateDirectories: true)

        try ReviewSessionController.clearLeftoverCloneFolder(clonePath: clone)

        #expect(!FileManager.default.fileExists(atPath: clone))
    }

    /// No folder at all: nothing to do, no error.
    @Test func missingFolderIsFine() throws {
        let base = Self.makeTempDir()
        defer { try? FileManager.default.removeItem(atPath: base) }

        try ReviewSessionController.clearLeftoverCloneFolder(clonePath: Self.path(base, "absent"))
    }

    /// Anything else is kept, and the error names the folder and says to
    /// remove it, rather than git's raw "not an empty directory".
    @Test(arguments: [
        "README.md",
        ".claude/settings.json",
        ".claude/skills/crow-review-pr/SKILL.md",
    ])
    func refusesFolderWithOtherContents(file: String) throws {
        let base = Self.makeTempDir()
        defer { try? FileManager.default.removeItem(atPath: base) }
        let clone = Self.path(base, "repo-pr-3")
        let target = Self.path(clone, file)
        try FileManager.default.createDirectory(
            atPath: Self.path(clone, ".claude/.cc-writes"), withIntermediateDirectories: true)
        try FileManager.default.createDirectory(
            atPath: (target as NSString).deletingLastPathComponent, withIntermediateDirectories: true)
        try "keep".write(toFile: target, atomically: true, encoding: .utf8)

        let error = #expect(throws: NSError.self) {
            try ReviewSessionController.clearLeftoverCloneFolder(clonePath: clone)
        }
        let message = error?.localizedDescription ?? ""
        #expect(message.contains(clone))
        #expect(message.contains("is not a git clone"))
        #expect(message.contains("Remove it"))
        #expect(FileManager.default.fileExists(atPath: target))
    }

    /// A link is never followed or treated as a leftover, even inside
    /// `.cc-writes/`: removing through it could reach outside the folder.
    @Test func refusesFolderWithSymlink() throws {
        let base = Self.makeTempDir()
        defer { try? FileManager.default.removeItem(atPath: base) }
        let outside = Self.path(base, "outside")
        try FileManager.default.createDirectory(atPath: outside, withIntermediateDirectories: true)
        try "keep".write(toFile: Self.path(outside, "file"), atomically: true, encoding: .utf8)
        let clone = Self.path(base, "repo-pr-4")
        let writes = Self.path(clone, ".claude/.cc-writes")
        try FileManager.default.createDirectory(atPath: writes, withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(
            atPath: Self.path(writes, "link"), withDestinationPath: outside)

        #expect(throws: NSError.self) {
            try ReviewSessionController.clearLeftoverCloneFolder(clonePath: clone)
        }
        #expect(FileManager.default.fileExists(atPath: clone))
        #expect(FileManager.default.fileExists(atPath: Self.path(outside, "file")))
    }

    /// `start-review`'s error carries the reason the kickoff logged.
    @Test func kickoffFailureMessage() {
        let url = "https://github.com/o/r/pull/1"
        #expect(ReviewKickoffFailure.message(prURL: url, failure: ReviewKickoffFailure(reason: "Failed to clone o/r"))
            == "Could not start a review for \(url): Failed to clone o/r")
        #expect(ReviewKickoffFailure.message(prURL: url, failure: nil) == "Could not start a review for \(url)")
    }
}
