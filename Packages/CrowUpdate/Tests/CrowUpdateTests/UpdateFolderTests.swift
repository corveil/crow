@testable import CrowUpdate
import Foundation
import Testing

@Suite struct UpdateFolderTests {
    @Test func theLaunchedBinaryGivesWayToTheActiveBuild() throws {
        let crow = try FakeCrow()
        let base = try crow.build("base"), new = try crow.build("new")
        let identity = try #require(BaseBinary.read(base.crowdPath))
        #expect(ActiveBuildLauncher.replacement(for: base.crowdPath, folder: crow.folder) == nil)
        try crow.folder.save(ActiveBuild(base: identity, build: new, previous: nil, state: crow.state))
        #expect(ActiveBuildLauncher.replacement(for: base.crowdPath, folder: crow.folder) == new.crowdPath)
        #expect(ActiveBuildLauncher.replacement(for: base.directory + "/crow", folder: crow.folder) == new.directory + "/crow")
        // The active build itself, and another clone's, go on as they are.
        #expect(ActiveBuildLauncher.replacement(for: new.crowdPath, folder: crow.folder) == nil)

        // Rebuilt by hand: that one is newer.
        try "#!/bin/bash\nexit 0\n".write(toFile: base.crowdPath, atomically: true, encoding: .utf8)
        #expect(ActiveBuildLauncher.replacement(for: base.crowdPath, folder: crow.folder) == nil)
    }

    @Test func aBuildThatIsGoneIsNotStarted() throws {
        let crow = try FakeCrow()
        let base = try crow.build("base"), new = try crow.build("new")
        try crow.folder.save(ActiveBuild(base: try #require(BaseBinary.read(base.crowdPath)), build: new, previous: nil, state: crow.state))
        try FileManager.default.removeItem(atPath: new.directory)
        #expect(ActiveBuildLauncher.replacement(for: base.crowdPath, folder: crow.folder) == nil)
    }

    @Test func onlyAWholeBuildThatKnowsTrialsIsTaken() throws {
        let crow = try FakeCrow()
        let build = try crow.build("good")
        let kept = try crow.folder.keep(buildIn: build.directory)
        #expect(kept.sha == "good" && kept.directory != build.directory)
        #expect(FileManager.default.isExecutableFile(atPath: kept.crowdPath))

        let stamp = build.directory + "/CrowDaemon_CrowDaemon.bundle/web/version.json"
        try #"{"version":"1.0","gitSha":"early","buildDate":""}"#.write(toFile: stamp, atomically: true, encoding: .utf8)
        #expect(throws: UpdateError("Crow early is older than safe updates, so it can't be tried and rolled back.")) {
            try UpdateFolder.inspect(build.directory)
        }
        try FileManager.default.removeItem(atPath: build.crowdPath)
        #expect(throws: UpdateError.self) { try UpdateFolder.inspect(build.directory) }
    }

    @Test func pruningKeepsWhatCanStillBeUsed() throws {
        let crow = try FakeCrow()
        let builds = try (1...4).map { try crow.build("b\($0)") }
        for id in ["old", "previous"] {
            try FileManager.default.createDirectory(at: crow.folder.snapshot(id), withIntermediateDirectories: true)
        }
        try crow.folder.save(ActiveBuild(
            base: try #require(BaseBinary.read(builds[0].crowdPath)), build: builds[1],
            previous: .init(build: builds[0], snapshotID: "previous"),
            state: crow.state))
        crow.folder.prune(keepingBuilds: 0)
        #expect(try FileManager.default.contentsOfDirectory(atPath: crow.folder.builds.path).sorted() == ["b1", "b2"])
        #expect(try FileManager.default.contentsOfDirectory(atPath: crow.folder.snapshots.path) == ["previous"])
    }

    /// Asked for while Crow was down: the launched binary runs it at the next
    /// start, before the build that doesn't start gets another chance.
    @Test func aRollbackAskedForWhileCrowIsDownWaitsForTheLaunchedBinary() throws {
        let crow = try FakeCrow()
        let base = try crow.build("base"), old = try crow.build("old"), new = try crow.build("new")
        #expect(throws: UpdateError.self) { try crow.folder.rollbackRecord() }
        var active = ActiveBuild(
            base: try #require(BaseBinary.read(base.crowdPath)), build: new,
            previous: .init(build: old, snapshotID: "first"), state: crow.state)
        try crow.folder.save(active)
        let record = try crow.folder.rollbackRecord()
        #expect(record.from == new && record.to == old && record.undoes == "first" && record.state == crow.state)

        #expect(!ActiveBuildLauncher.rollbackWaits(for: base.crowdPath, folder: crow.folder))
        try crow.folder.save(record)
        #expect(ActiveBuildLauncher.rollbackWaits(for: base.crowdPath, folder: crow.folder))
        #expect(!ActiveBuildLauncher.rollbackWaits(for: new.crowdPath, folder: crow.folder))
        let lock = SupervisorLock.acquire(in: crow.folder)
        #expect(!ActiveBuildLauncher.rollbackWaits(for: base.crowdPath, folder: crow.folder))
        withExtendedLifetime(lock) {}

        #expect(ActiveBuildLauncher.launchPath(for: new.directory + "/crow", folder: crow.folder) == base.directory + "/crow")
        #expect(ActiveBuildLauncher.launchPath(for: "/usr/bin/crow", folder: crow.folder) == "/usr/bin/crow")

        active.previous = nil
        try crow.folder.save(active)
        #expect(throws: UpdateError.self) { try crow.folder.rollbackRecord() }
    }

    @Test func theProbeNeedsAGoodAnswer() throws {
        #expect(!HealthProbe.answers(host: "127.0.0.1", port: 1, timeout: 1))
    }

    @Test func theSnapshotLeavesOutWhatIsNotState() throws {
        let crow = try FakeCrow()
        for name in ["crow.sock.lock", "web-diag.jsonl", "crowd.log", "store.json.bak", "agent-runtime.sqlite-shm"] { try crow.write(name, "x") }
        let snapshot = StateSnapshot(folder: crow.folder.snapshot("one"), state: crow.state)
        try snapshot.take()
        #expect(try FileManager.default.contentsOfDirectory(atPath: snapshot.before.path).sorted()
            == ["agent-runtime.sqlite", "agent-runtime.sqlite-wal", "config.json", "releases", "store.json"])
        #expect(snapshot.size() > 0)
    }
}
