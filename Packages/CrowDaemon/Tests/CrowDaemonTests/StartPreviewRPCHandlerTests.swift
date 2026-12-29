import CrowClaude
import CrowCore
import CrowEngine
import CrowIPC
import CrowPersistence
import Foundation
import Testing
@testable import CrowDaemon

/// `start-preview` and `start-options` (crow#1988), over a fixture tracker.
@Suite("start-preview and start-options (crow#1988)")
struct StartPreviewRPCHandlerTests {
    private func handlers(_ asked: LockedCount) async throws -> ([String: CommandRouter.Handler], String) {
        AgentRegistry.shared.register(ClaudeCodeAgent())
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("crow-1988-\(UUID().uuidString.prefix(8))").path
        try ConfigStore.saveConfig(
            AppConfig(workspaces: [WorkspaceInfo(name: "Acme", alwaysInclude: ["acme/*"])]), devRoot: root)
        let io = StartPreview.IO(
            item: { _ in asked.add(); return .success(.init(title: "Fix login", author: "pat", state: "open")) },
            login: { "pat" }, listClones: { _ in [] })
        return (makeStartPreviewHandlers(
            appState: await MainActor.run { AppState() }, devRoot: root, agentRuntime: nil, io: io), root)
    }

    final class LockedCount: @unchecked Sendable {
        private let lock = NSLock()
        private var count = 0
        func add() { lock.withLock { count += 1 } }
        var value: Int { lock.withLock { count } }
    }

    @Test func aPullRequestLinkComesBackAsYours() async throws {
        let asked = LockedCount()
        let (handlers, root) = try await handlers(asked)
        defer { try? FileManager.default.removeItem(atPath: root) }
        let preview = try #require(handlers["start-preview"])
        let answer = try await preview(["url": .string(" https://github.com/acme/api/pull/7/files ")])
        #expect(answer["kind"] == .string("pull_request"))
        #expect(answer["url"] == .string("https://github.com/acme/api/pull/7"))
        #expect(answer["mine"] == .bool(true))
        #expect(answer["title"] == .string("Fix login"))
        #expect(asked.value == 1)
    }

    @Test func aBadURLIsRefusedBeforeAnythingIsRead() async throws {
        let asked = LockedCount()
        let (handlers, root) = try await handlers(asked)
        defer { try? FileManager.default.removeItem(atPath: root) }
        let preview = try #require(handlers["start-preview"])
        let bad: [[String: JSONValue]] = [
            [:], ["url": .string("  ")], ["url": .string("https://x/issues/1\nrm")],
            ["url": .string("https://x/" + String(repeating: "a", count: 10_000))],
        ]
        for params in bad {
            await #expect(throws: (any Error).self) { _ = try await preview(params) }
        }
        #expect(asked.value == 0)
    }

    @Test func optionsListClaudeAndTheDefaults() async throws {
        let (handlers, root) = try await handlers(LockedCount())
        defer { try? FileManager.default.removeItem(atPath: root) }
        let options = try #require(handlers["start-options"])
        let answer = try await options([:])
        let kinds = answer["agents"]?.arrayValue?.compactMap { $0.objectValue?["kind"]?.stringValue } ?? []
        #expect(kinds.first == "claude-code")
        #expect(kinds.allSatisfy { ["claude-code", "codex", "opencode", "grok", "antigravity"].contains($0) })
        for kind in ["work", "manager", "review"] {
            #expect(answer["defaults"]?.objectValue?[kind]?.objectValue?["permission_mode"]?.stringValue?.isEmpty == false)
        }
    }
}
