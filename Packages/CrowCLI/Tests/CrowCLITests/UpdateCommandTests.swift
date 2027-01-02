import ArgumentParser
import CrowIPC
import CrowUpdate
import Foundation
import Testing
@testable import CrowCLILib

@Suite struct UpdateCommandTests {
    private func status(_ id: String, _ phase: String, reason: String? = nil) -> [String: JSONValue] {
        ["id": .string("u1"), "last": .object([
            "id": .string(id), "phase": .string(phase), "reason": reason.map(JSONValue.string) ?? .null,
        ])]
    }

    @Test func startTakesACommitOrABuild() throws {
        let commit = try #require(try CrowCommand.parseAsRoot(["update", "start", "--commit", "abc1234"]) as? UpdateStart)
        #expect(commit.params() == ["commit": .string("abc1234")])
        let build = try #require(try CrowCommand.parseAsRoot(["update", "start", "--build", ".build/debug"]) as? UpdateStart)
        #expect(build.params(in: "/src/crow") == ["build": .string("/src/crow/.build/debug")])
        #expect(throws: (any Error).self) { try CrowCommand.parseAsRoot(["update", "start", "--commit", "abc1234", "--build", "x"]) }
        let builds = try #require(try CrowCommand.parseAsRoot(["machines", "builds", "--refresh"]) as? MachinesBuilds)
        #expect(builds.params() == ["refresh": .bool(true)])
    }

    @Test func waitingEndsWithTheUpdate() throws {
        #expect(UpdateFollower.step(status("u1", "trial"), id: "u1") == .going("trial"))
        #expect(UpdateFollower.step(status("u1", "watching"), id: "u1") == .succeeded)
        #expect(UpdateFollower.step(status("u1", "rolled_back", reason: "It crashed."), id: "u1") == .failed("It crashed."))
        // Crow went back by itself after the trial, which is a record of its own.
        #expect(UpdateFollower.step(status("u2", "done", reason: "It hung."), id: "u1") == .failed("It hung."))

        struct Down: Error {}
        var answers: [Result<[String: JSONValue], any Error>] = [
            .success(status("u1", "building")), .failure(Down()), .failure(Down()), .success(status("u1", "watching")),
        ]
        try UpdateFollower.finish(status("u1", "building"), wait: true, interval: 0) { try answers.removeFirst().get() }
        #expect(answers.isEmpty)
        #expect(throws: ExitCode(1)) {
            try UpdateFollower.finish(status("u1", "building"), wait: true, interval: 0) { status("u1", "failed", reason: "no") }
        }
        #expect(throws: ValidationError.self) {
            try UpdateFollower.finish(status("u1", "trial"), wait: true, silence: 0, interval: 0) { throw Down() }
        }
    }

    /// A build that passed its trial and later doesn't start any more leaves
    /// nobody to ask, so the rollback is written down for the next start.
    @Test func withCrowdDownTheRollbackWaitsForTheNextStart() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("rollback-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let folder = UpdateFolder(root: root)
        #expect(throws: ValidationError.self) { try UpdateRollback.leaveForNextStart(in: folder) }

        func build(_ sha: String) throws -> StagedBuild {
            let directory = folder.builds.appendingPathComponent(sha)
            let web = directory.appendingPathComponent("CrowDaemon_CrowDaemon.bundle/web")
            try FileManager.default.createDirectory(at: web, withIntermediateDirectories: true)
            try Data(#"{"version":"1","gitSha":"\#(sha)","buildDate":"","updateProtocol":1}"#.utf8).write(to: web.appendingPathComponent("version.json"))
            for name in ["crow", "crowd"] {
                FileManager.default.createFile(atPath: directory.appendingPathComponent(name).path, contents: nil, attributes: [.posixPermissions: 0o755])
            }
            return try UpdateFolder.inspect(directory.path)
        }
        let old = try build("old"), new = try build("new")
        try folder.save(ActiveBuild(
            base: try #require(BaseBinary.read(old.crowdPath)), build: new, previous: .init(build: old, snapshotID: "s"),
            state: StateLocation(appSupport: root.path, config: "/none")))
        #expect(try UpdateRollback.leaveForNextStart(in: folder) == "old")
        #expect(folder.record()?.kind == .rollback && folder.record()?.phase == .stopping)
        // Not over one that is under way.
        #expect(throws: ValidationError.self) { try UpdateRollback.leaveForNextStart(in: folder) }
    }
}
