import CrowCore
import CrowEngine
import CrowIPC
import CrowPersistence
import Foundation
import Testing
@testable import CrowDaemon

/// The CI queue controller's RPCs (crow#1787): `get-ci-queue`, `ci-queue-set`
/// and `ci-queue-control`, against a temporary devRoot. No GitHub: the
/// controller's IO is a stub, and nothing here starts its loop.
@Suite("CI queue RPCs (crow#1787)")
@MainActor
struct CIQueueRPCHandlerTests {
    func devRoot() throws -> String {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("ciq-rpc-\(UUID().uuidString)")
        try FileManager.default.createDirectory(
            at: dir.appendingPathComponent(".claude"), withIntermediateDirectories: true)
        return dir.path
    }

    func controller(devRoot: String) -> CIQueueController {
        let io = CIQueueController.IO(
            readPR: { _, _ in .failure(CIQueueIOError("offline")) },
            labeledOpen: { _ in [] },
            behindBy: { _, _, _ in 0 },
            addLabel: { _, _, _ in nil },
            removeLabel: { _, _, _ in nil },
            updateBranch: { _, _ in nil })
        return CIQueueController(
            appState: AppState(), store: CIQueueControlsStore(devRoot: devRoot), io: io,
            enabledProvider: { ConfigStore.loadConfig(devRoot: devRoot)?.ciQueue.enabled ?? false })
    }

    func call(_ handlers: [String: CommandRouter.Handler], _ method: String,
              _ params: [String: JSONValue] = [:]) async throws -> [String: JSONValue] {
        try await handlers[method]!(params)
    }

    @Test func setWritesTheFlagAndStatusReadsIt() async throws {
        let root = try devRoot()
        let handlers = makeCIQueueHandlers(controller: controller(devRoot: root), devRoot: root)
        var status = try await call(handlers, "get-ci-queue")
        #expect(status["enabled"] == .bool(false), "off by default")

        let result = try await call(handlers, "ci-queue-set", ["enabled": .bool(true)])
        #expect(result["ci_queue"] == .object(["enabled": .bool(true)]))
        #expect(ConfigStore.loadConfig(devRoot: root)?.ciQueue.enabled == true)
        status = try await call(handlers, "get-ci-queue")
        #expect(status["enabled"] == .bool(true))
    }

    @Test func setNeedsABoolean() async throws {
        let root = try devRoot()
        let handlers = makeCIQueueHandlers(controller: nil, devRoot: root)
        await #expect(throws: DaemonRPCError.self) { try await call(handlers, "ci-queue-set") }
        await #expect(throws: DaemonRPCError.self) {
            try await call(handlers, "ci-queue-set", ["enabled": .string("yes")])
        }
    }

    @Test func controlWritesTheQueueFile() async throws {
        let root = try devRoot()
        let handlers = makeCIQueueHandlers(controller: controller(devRoot: root), devRoot: root)
        let result = try await call(
            handlers, "ci-queue-control", ["repo": .string("O/R"), "action": .string("hold"), "pr": .int(12)])
        #expect(result["ok"] == .bool(true))
        #expect(try CIQueueControlsStore(devRoot: root).load(repo: "o/r")?.hold == [12])
        _ = try await call(handlers, "ci-queue-control", ["repo": .string("o/r"), "action": .string("stop")])
        #expect(try CIQueueControlsStore(devRoot: root).load(repo: "o/r")?.stopped == true)
    }

    @Test func controlRejectsBadInput() async throws {
        let root = try devRoot()
        let handlers = makeCIQueueHandlers(controller: controller(devRoot: root), devRoot: root)
        for params: [String: JSONValue] in [
            ["repo": .string("o/r"), "action": .string("merge"), "pr": .int(1)],  // no such action
            ["action": .string("hold"), "pr": .int(1)],                           // no repo
            ["repo": .string("o/r"), "action": .string("hold")],                  // no PR
            ["repo": .string("../x"), "action": .string("stop")],                 // not owner/name
            ["repo": .string("o/r"), "action": .string("hold"), "pr": .int(-3)],
        ] {
            await #expect(throws: DaemonRPCError.self) { try await call(handlers, "ci-queue-control", params) }
        }
    }

    @Test func controlWithoutAControllerIsAnApplicationError() async throws {
        let handlers = makeCIQueueHandlers(controller: nil, devRoot: try devRoot())
        await #expect(throws: DaemonRPCError.self) {
            try await call(handlers, "ci-queue-control", ["repo": .string("o/r"), "action": .string("stop")])
        }
    }
}
