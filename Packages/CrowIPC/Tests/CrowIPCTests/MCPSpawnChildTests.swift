import CrowCore
import Foundation
import Testing
@testable import CrowIPC

/// crow#1823: `spawn_child` only shapes arguments. It sends a fixed set of
/// keys and `mcp_origin`, rebuilds a pull request URL from its parts, and
/// refuses a malformed call before it reaches crowd. crowd's guards (the
/// budget, the marker, the audit, the parent's opt-out) are tested in
/// CrowEngine's `MCPSpawnChildGuardTests`.
@Suite("MCP spawn_child (crow#1823)")
struct MCPSpawnChildTests {
    static let caller = MCPCaller(
        kind: .oauth, credentialID: UUID(uuidString: "1A2B3C4D-0000-0000-0000-000000000001")!,
        tokenID: UUID(), label: "Claude", tokenPrefix: "AbCd1234")

    final class Recorder: @unchecked Sendable {
        private let lock = NSLock()
        private var _calls: [(String, [String: JSONValue])] = []
        let reply: [String: JSONValue]
        init(reply: [String: JSONValue] = [:]) { self.reply = reply }
        var calls: [(String, [String: JSONValue])] { lock.withLock { _calls } }
        var invoke: MCPInvoke {
            { [self] method, params in
                lock.withLock { _calls.append((method, params)) }
                return reply
            }
        }
    }

    @Test func aTaskSendsTheTaskRepoAndCaller() async throws {
        let parent = UUID()
        let recorder = Recorder(reply: [
            "session_id": .string(UUID().uuidString), "name": .string("crow-bump"), "branch": .string("feature/bump"),
            "worktree_path": .string("/dev/Corveil/crow-bump"), "agent_started": .bool(true),
            "prompt_path": .string("/dev/.claude/prompts/x.md"), "internal": .string("dropped"),
        ])
        let result = try await MCPToolCatalog.spawnChild.run([
            "task": .string("Bump the SDK\nand its lockfile"), "repo": .string("crow"),
            "workspace": .string("Corveil"), "name": .string("crow-bump"), "base_branch": .string("main"),
            "parent_session_id": .string(parent.uuidString.lowercased()),
        ], recorder.invoke, caller: Self.caller)
        let (method, params) = try #require(recorder.calls.first)
        #expect(method == "spawn-child")
        #expect(Set(params.keys) == [
            "task", "repo", "workspace", "name", "base_branch", "parent_session_id", "mcp_origin",
        ])
        #expect(params["task"] == .string("Bump the SDK\nand its lockfile"))
        #expect(params["parent_session_id"] == .string(parent.uuidString))
        #expect(try MCPWriteOrigin.from(params: params)?.tool == "spawn_child")
        let out = try #require(result.objectValue)
        #expect(out["session_id"] != nil && out["branch"] != nil && out["agent_started"] == .bool(true))
        #expect(out["internal"] == nil)
        #expect(out["prompt_path"] == nil, "a remote caller gets no dev-root paths it didn't need")
    }

    @Test func aPRURLIsRebuiltFromItsParts() async throws {
        let recorder = Recorder()
        _ = try await MCPToolCatalog.spawnChild.run([
            "pr_url": .string("https://github.com/Corveil/crow/pull/1870/files#diff-1"),
        ], recorder.invoke, caller: Self.caller)
        let (_, params) = try #require(recorder.calls.first)
        #expect(Set(params.keys) == ["pr_url", "mcp_origin"])
        #expect(params["pr_url"] == .string("https://github.com/Corveil/crow/pull/1870"))
    }

    @Test(arguments: [
        [:] as [String: JSONValue],
        ["task": .string("x")],
        ["repo": .string("crow")],
        ["task": .string("x"), "repo": .string("crow"), "pr_url": .string("https://github.com/a/b/pull/1")],
        ["pr_url": .string("https://github.com/a/b/pull/1"), "repo": .string("b")],
        ["pr_url": .string("https://github.com/a/b/pull/1"), "base_branch": .string("main")],
        ["pr_url": .string("https://github.com/a/b/issues/1")],
        ["pr_url": .string("https://evil.example/a/b/pull/1")],
        ["task": .string("   "), "repo": .string("crow")],
        ["task": .string("x\u{1B}[2J"), "repo": .string("crow")],
        ["task": .int(1), "repo": .string("crow")],
        ["task": .string("x"), "repo": .string("crow"), "parent_session_id": .string("me")],
        ["task": .string("x"), "repo": .string("crow"), "name": .string("a\u{07}b")],
        ["task": .string("x"), "repo": .string("crow"), "workspace": .string(" ")],
    ])
    func badInputNeverReachesCrowd(arguments: [String: JSONValue]) async {
        let recorder = Recorder()
        await #expect(throws: MCPToolInputError.self, "\(arguments)") {
            _ = try await MCPToolCatalog.spawnChild.run(arguments, recorder.invoke, caller: Self.caller)
        }
        #expect(recorder.calls.isEmpty)
    }

    @Test func itIsASpawnToolOverItsOwnRPC() {
        let tool = MCPToolCatalog.spawnChild
        #expect(tool.scope == .sessionsSpawn)
        #expect(tool.backingMethods == ["spawn-child"])
        #expect(!tool.description.contains("trial"))
        // It is also how a client starts a session with no ticket and no parent.
        #expect(tool.title == "Start a work session with no ticket")
        #expect(tool.description.contains("Without one it is a top-level"))
        #expect(tool.description.contains("shared with every sessions:spawn tool"))
        let properties = tool.inputSchema.objectValue?["properties"]?.objectValue
        #expect(Set(properties.map { Array($0.keys) } ?? []) == [
            "task", "repo", "pr_url", "workspace", "name", "base_branch", "parent_session_id", "notify",
        ])
        #expect(properties?["notify"]?.objectValue?["type"] == .string("boolean"))
    }

    // crow#1831: `notify: false` sends the parent no child notices about this child.
    @Test func notifyGoesThroughAsABoolean() async throws {
        let recorder = Recorder(reply: ["session_id": .string(UUID().uuidString), "notify_parent": .bool(false)])
        let result = try await MCPToolCatalog.spawnChild.run([
            "task": .string("x"), "repo": .string("crow"), "notify": .bool(false),
        ], recorder.invoke, caller: Self.caller)
        let (_, params) = try #require(recorder.calls.first)
        #expect(params["notify"] == .bool(false))
        #expect(result.objectValue?["notify_parent"] == .bool(false))

        let quiet = Recorder()
        await #expect(throws: MCPToolInputError.self) {
            _ = try await MCPToolCatalog.spawnChild.run([
                "task": .string("x"), "repo": .string("crow"), "notify": .string("no"),
            ], quiet.invoke, caller: Self.caller)
        }
        #expect(quiet.calls.isEmpty)
    }
}
