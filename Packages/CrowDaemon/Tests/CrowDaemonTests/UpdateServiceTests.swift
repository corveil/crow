import CrowCore
import CrowIPC
import CrowUpdate
@testable import CrowDaemon
import Foundation
import Testing

/// Building and handing over (ADR 0058), with git and make faked and every
/// file in a scratch folder. What the supervisor does next is tested in
/// CrowUpdate, with real processes.
@Suite struct UpdateServiceTests {
    private static let running = String(repeating: "a", count: 40)
    private static let newest = String(repeating: "b", count: 40)
    private static let older = String(repeating: "c", count: 40)

    private final class World: @unchecked Sendable {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("crow-updates-\(UUID().uuidString)", isDirectory: true)
        let lock = NSLock()
        var commands: [[String]] = []
        var handed: [UpdateRecord] = []
        var builds = true
        var freeBytes: Int64 = 1 << 40
        var folder: UpdateFolder { UpdateFolder(root: root.appendingPathComponent("support/update", isDirectory: true)) }
        var clone: URL { root.appendingPathComponent("clone/.build/debug", isDirectory: true) }

        init() throws {
            try FileManager.default.createDirectory(at: root.appendingPathComponent("support"), withIntermediateDirectories: true)
            try Data("{}".utf8).write(to: root.appendingPathComponent("support/store.json"))
            try Self.makeBuild(clone, sha: UpdateServiceTests.running)
        }

        deinit { try? FileManager.default.removeItem(at: root) }

        static func makeBuild(_ directory: URL, sha: String, runtime: Bool = true) throws {
            let bundle = directory.appendingPathComponent("CrowDaemon_CrowDaemon.bundle", isDirectory: true)
            for name in ["web", "agent-runtime"] {
                try FileManager.default.createDirectory(at: bundle.appendingPathComponent(name), withIntermediateDirectories: true)
            }
            try Data(#"{"version":"1.0","gitSha":"\#(sha.prefix(7))","gitShaFull":"\#(sha)","buildDate":"","updateProtocol":1}"#.utf8)
                .write(to: bundle.appendingPathComponent("web/version.json"))
            if runtime { try Data().write(to: bundle.appendingPathComponent("agent-runtime/agent-runtime.mjs")) }
            for name in ["crowd", "crow"] {
                let path = directory.appendingPathComponent(name).path
                FileManager.default.createFile(atPath: path, contents: Data("#!/bin/sh\n".utf8), attributes: [.posixPermissions: 0o755])
            }
        }

        /// Git and make, as `UpdateService` uses them.
        func tool(_ command: [String], _ directory: URL?) -> (Int32, String) {
            lock.withLock { commands.append(command) }
            switch command.prefix(2).joined(separator: " ") {
            case "git clone":
                for name in [".git", ".build"] {
                    try? FileManager.default.createDirectory(atPath: command.last! + "/" + name, withIntermediateDirectories: true)
                }
                // As the update before this one left it.
                try? Data().write(to: URL(fileURLWithPath: command.last! + "/.build/debug.yaml"))
                return (0, "")
            case "git rev-parse":
                let asked = command.last!.replacingOccurrences(of: "^{commit}", with: "")
                let known = ["origin/main": UpdateServiceTests.newest, "ccccccc": UpdateServiceTests.older, "aaaaaaa": UpdateServiceTests.running]
                return known[asked].map { (0, $0 + "\n") } ?? (1, "")
            case "git merge-base":
                let order = [UpdateServiceTests.older, UpdateServiceTests.running, UpdateServiceTests.newest]
                let target = order.firstIndex(of: command[3])!
                let of = command[4] == "origin/main" ? 2 : order.firstIndex(of: command[4])!
                return (target <= of ? 0 : 1, "")
            case "nice -n":
                let plan = directory!.appendingPathComponent(".build/debug.yaml").path
                guard builds, !FileManager.default.fileExists(atPath: plan) else { return (2, "") }
                try? Self.makeBuild(directory!.appendingPathComponent(".build/debug"), sha: UpdateServiceTests.newest, runtime: builds)
                return (0, "")
            default: return (0, "")
            }
        }

        func service(
            program: String? = nil, webDir: String? = nil, sha: String = UpdateServiceTests.running
        ) -> UpdateService {
            let path = program ?? clone.appendingPathComponent("crowd").path
            return UpdateService(host: .init(
                folder: folder, program: path, launched: BaseBinary.read(path),
                build: BuildInfo(version: "1.0", gitSha: String(sha.prefix(7)), gitShaFull: sha, buildDate: ""),
                state: StateLocation(appSupport: root.appendingPathComponent("support").path, config: root.appendingPathComponent("config.json").path),
                webDir: webDir, configuration: "debug",
                run: { self.tool($0, $1) }, freeBytes: { _ in self.freeBytes },
                handOver: { record in self.lock.withLock { self.handed.append(record) } }, changed: {}))
        }
    }

    @Test func itBuildsTheNewestMainAndHandsOver() async throws {
        let world = try World()
        let service = world.service()
        let before = await service.status()
        #expect(before["can_update"] == .bool(true) && before["can_roll_back"] == .bool(false) && before["last"] == .null)

        let began = try await service.start()
        #expect(began.phase == .building)
        await service.wait()

        let record = try #require(world.handed.first)
        #expect(world.handed.count == 1 && record.id == began.id && record.phase == .stopping)
        #expect(record.to?.sha == "bbbbbbb" && record.from.sha == "aaaaaaa")
        // Both are Crow's own copies: building again in either folder can't
        // change what a rollback goes back to.
        for build in [record.from, record.to] {
            #expect(build?.directory.hasPrefix(world.folder.builds.path) == true)
        }
        #expect(record.base.path == world.clone.appendingPathComponent("crowd").path)
        #expect(world.folder.record()?.phase == .stopping)
        #expect(world.commands.contains(["nice", "-n", "10", "make", "daemon", "CONFIG=debug"]))
        // A second one waits for the restart.
        await #expect(throws: UpdateError("An update is already under way.")) { try await service.start() }
    }

    @Test(arguments: [("ccccccc", "older than this Crow"), ("aaaaaaa", "already at"), ("ddddddd", "isn't a commit of Crow's main branch")])
    func aCommitHasToBeNewerAndOnMain(commit: String, problem: String) async throws {
        let world = try World()
        let service = world.service()
        _ = try await service.start(commit: commit)
        await service.wait()
        #expect(world.folder.record()?.phase == .failed)
        #expect(world.folder.record()?.reason?.contains(problem) == true)
        #expect(world.handed.isEmpty && !world.commands.contains { $0.contains("make") })
    }

    @Test func aCommitIsAHashAndNothingElse() async throws {
        let world = try World()
        for text in ["main", "--upload-pack=x", "HEAD~1", "ABCDEF1"] {
            await #expect(throws: UpdateError.self) { try await world.service().start(commit: text) }
        }
        #expect(world.commands.isEmpty && world.folder.record() == nil)
    }

    @Test func aBuildThatFailsChangesNothing() async throws {
        let world = try World()
        world.builds = false
        let service = world.service()
        _ = try await service.start()
        await service.wait()
        #expect(world.folder.record()?.reason?.contains("couldn't be built") == true)
        #expect(world.folder.active() == nil && world.handed.isEmpty)
        #expect(await service.status()["can_update"] == .bool(true))
    }

    @Test func itNeedsRoom() async throws {
        let world = try World()
        world.freeBytes = 1 << 30
        let service = world.service()
        _ = try await service.start()
        await service.wait()
        #expect(world.folder.record()?.reason?.hasPrefix("There isn't enough room") == true && world.commands.isEmpty)
    }

    @Test func aBuildWithoutTheAgentRuntimeIsRefused() async throws {
        let world = try World()
        let built = world.root.appendingPathComponent("mine", isDirectory: true)
        try World.makeBuild(built, sha: Self.newest, runtime: false)
        let service = world.service()
        _ = try await service.start(directory: built.path)
        await service.wait()
        #expect(world.folder.record()?.reason?.contains("no agent runtime") == true && world.handed.isEmpty)
    }

    @Test func whatCantBeUpdatedSaysWhy() async throws {
        let world = try World()
        let app = world.root.appendingPathComponent("Crow.app/Contents/MacOS", isDirectory: true)
        try World.makeBuild(app, sha: Self.running)
        #expect(await world.service(program: app.appendingPathComponent("crowd").path).status()["cannot_update_reason"]?
            .stringValue?.contains("Crow app from a release") == true)
        #expect(await world.service(webDir: "/src/web").status()["can_update"] == .bool(false))

        let service = world.service()
        try Data("#!/bin/sh\n# rebuilt\n".utf8).write(to: world.clone.appendingPathComponent("crowd"))
        await #expect(throws: UpdateError("Crow was rebuilt by hand since it started. Restart it first.")) { try await service.start() }
    }

    @Test func goingBackNeedsTheBuildAnUpdatePutInPlace() async throws {
        let world = try World()
        await #expect(throws: UpdateError.self) { try await world.service().rollBack() }

        let folder = world.folder
        let old = try folder.keep(buildIn: world.clone.path)
        let made = world.root.appendingPathComponent("new", isDirectory: true)
        try World.makeBuild(made, sha: Self.newest)
        let new = try folder.keep(buildIn: made.path)
        let state = StateLocation(appSupport: world.root.appendingPathComponent("support").path, config: "/none")
        try folder.save(ActiveBuild(
            base: try #require(BaseBinary.read(world.clone.appendingPathComponent("crowd").path)), build: new,
            previous: .init(build: old, snapshotID: "s1"), state: state))

        // The launched binary was built again by hand, so that one runs.
        await #expect(throws: UpdateError.self) { try await world.service().rollBack() }

        let service = world.service(program: new.crowdPath, sha: Self.newest)
        #expect(await service.status()["previous"]?.objectValue?["sha"] == .string("aaaaaaa"))
        let record = try await service.rollBack()
        #expect(record.kind == .rollback && !record.automatic && record.to == old && record.undoes == "s1")
        #expect(world.handed == [record] && folder.record()?.id == record.id)
    }

    @Test func buildsGetNoKeyAndNoCrowSetting() {
        let kept = UpdateService.Host.buildEnvironment([
            "PATH": "/bin", "HOME": "/h", "ANTHROPIC_CUSTOM_HEADERS": "x", "CROW_VERSION": "9", "GIT_DIR": "/x", "CLAUDE_CONFIG_DIR": "/c",
        ])
        #expect(kept == ["PATH": "/bin", "HOME": "/h", "GIT_TERMINAL_PROMPT": "0"])
    }

    @Test func onlyThisMachineMayUpdateIt() {
        for method in ["update-start", "update-rollback"] {
            #expect(RPCWebSocketHandler.localOnlyDenial(for: JSONRPCRequest(id: 1, method: method, params: [:]), devRoot: "/none") != nil)
        }
        for method in ["update-get", "machines-builds-get"] {
            #expect(RPCWebSocketHandler.localOnlyDenial(for: JSONRPCRequest(id: 1, method: method, params: [:]), devRoot: "/none") == nil)
        }
    }

    @Test func aToolsOutputGoesToTheLogAndBack() async throws {
        let world = try World()
        let log = world.root.appendingPathComponent("build.log")
        #expect(await UpdateService.Host.runTool(["sh", "-c", "echo one"], in: nil, log: log) == (0, "one\n"))
        #expect(await UpdateService.Host.runTool(["sh", "-c", "echo two >&2; exit 3"], in: world.root, log: log) == (3, "two\n"))
        #expect(try String(contentsOf: log, encoding: .utf8) == "one\ntwo\n")
    }
}
