import CrowCore
import CrowEngine
import CrowIPC
import CrowPersistence
import Foundation
import Testing
@testable import CrowDaemon

/// `spawn-child` (crow#1823) through crowd's handler: its refusals come back
/// as errors whose message says why, before anything is created. The runner's
/// git work is tested in CrowEngine's `ChildSpawnRunnerTests`; nothing here
/// reaches git, GitHub or an agent (ADR 0012).
@Suite("spawn-child RPC (crow#1823)")
@MainActor
struct ChildSpawnRPCHandlerTests {

    /// Every read fails: a refusal that needs git or GitHub can't be reached.
    static let offline = ChildSpawnIO(
        git: { _, _ in .failure(StartWorkIOError("offline")) },
        fetchPR: { _, _ in .failure(StartWorkIOError("offline")) },
        listClones: { _ in [] },
        fileExists: { _ in false },
        writeFile: { _, _ in })

    struct Fixture {
        let root: String
        let appState: AppState
        let handlers: [String: CommandRouter.Handler]
    }

    private func fixture(sdk: Bool = true, cap: Int = 5) throws -> Fixture {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("spawn-child-rpc-\(UUID().uuidString)")
        try FileManager.default.createDirectory(
            at: dir.appendingPathComponent(".claude"), withIntermediateDirectories: true)
        var config = AppConfig(workspaces: [WorkspaceInfo(name: "Corveil", alwaysInclude: ["acme/*"])])
        config.sdkRuntime = SDKRuntimeSettings(enabled: sdk, byKind: ["work": .sdk])
        config.defaults.maxLiveChildren = cap
        try ConfigStore.saveConfig(config, devRoot: dir.path)
        let appState = AppState()
        let store = JSONStore(directory: dir.appendingPathComponent("store"))
        let handlers = makeChildSpawnHandlers(
            appState: appState, store: store, devRoot: dir.path, agentRuntime: nil, sessionService: nil,
            io: Self.offline)
        return Fixture(root: dir.path, appState: appState, handlers: handlers)
    }

    private func message(_ f: Fixture, _ params: [String: JSONValue]) async -> String? {
        do {
            _ = try await f.handlers["spawn-child"]!(params)
            return nil
        } catch {
            return error.localizedDescription
        }
    }

    @Test func theSDKRuntimeOffIsRefusedNamingTheSetting() async throws {
        let f = try fixture(sdk: false)
        defer { try? FileManager.default.removeItem(atPath: f.root) }
        let text = await message(f, ["task": .string("x"), "repo": .string("widgets")])
        #expect(text?.contains("--work-runtime sdk") == true)
    }

    @Test func aParentAtItsCapIsRefusedListingItsChildren() async throws {
        let f = try fixture(cap: 1)
        defer { try? FileManager.default.removeItem(atPath: f.root) }
        let parent = Session(name: "parent")
        f.appState.sessions = [parent, Session(name: "first-child", parentSessionID: parent.id, notifyParent: true)]
        let text = await message(f, [
            "task": .string("x"), "repo": .string("widgets"), "parent_session_id": .string(parent.id.uuidString),
        ])
        #expect(text?.contains("first-child") == true)
        #expect(f.appState.sessions.count == 2)
    }

    @Test func malformedParamsAreInvalidParams() async throws {
        let f = try fixture()
        defer { try? FileManager.default.removeItem(atPath: f.root) }
        for params: [String: JSONValue] in [
            [:], ["task": .string("x")], ["pr_url": .string("https://github.com/acme/w/pull/1"), "repo": .string("w")],
            ["task": .string("x"), "repo": .string("w"), "parent_session_id": .string("nope")],
        ] {
            await #expect(throws: DaemonRPCError.self, "\(params)") { _ = try await f.handlers["spawn-child"]!(params) }
        }
    }

    @Test func anMCPCallIsRefusedTheSameWay() async throws {
        let f = try fixture(sdk: false)
        defer { try? FileManager.default.removeItem(atPath: f.root) }
        let caller = MCPCaller.stdio(session: nil)
        let text = await message(f, [
            "task": .string("x"), "repo": .string("widgets"),
            MCPWriteOrigin.paramKey: MCPWriteOrigin(caller: caller, tool: "spawn_child").json,
        ])
        #expect(text?.contains("--work-runtime sdk") == true)
    }

    /// Files attached in New are checked before anything is created.
    @Test func anAttachedFileThatIsGoneIsRefusedBeforeAnythingIsCreated() async throws {
        let f = try fixture()
        defer { try? FileManager.default.removeItem(atPath: f.root) }
        let attachments = JSONValue.object([
            "draft": .string(UUID().uuidString), "names": .array([.string("drop-1-shot.png")]),
        ])
        let params: [String: JSONValue] = [
            "task": .string("x"), "repo": .string("widgets"), "workspace": .string("Corveil"),
            "attachments": attachments,
        ]
        #expect(await message(f, params)?.contains("drop-1-shot.png isn't on this machine any more") == true)
        let mcp = params.merging([
            MCPWriteOrigin.paramKey: MCPWriteOrigin(caller: .stdio(session: nil), tool: "spawn_child").json,
        ]) { $1 }
        #expect(await message(f, mcp)?.contains("aren't accepted over MCP") == true)
        #expect(f.appState.sessions.isEmpty)
    }

    @Test func attachedFilesDontGoToAnotherMachine() {
        let params: [String: JSONValue] = ["attachments": .object([:])]
        #expect(throws: RPCError.self) {
            try refuseOptionsElsewhere(params, keys: [StartAttachments.paramKey], host: "studio")
        }
        #expect(throws: Never.self) {
            try refuseOptionsElsewhere(params, keys: [StartAttachments.paramKey], host: "this")
        }
    }

    @Test func theLaneIsTheParent() {
        #expect(RPCLanePolicy.rules["spawn-child"] == .on("parent_session_id"))
    }

    /// The retry names the prompt file only when it was written: a missing
    /// file fails the retry, and an old one could hold another session's brief.
    @Test func theRetryHintNamesThePromptFileOnlyWhenItExists() {
        let id = "3F2C9A10-1111-4222-8333-444455556666"
        #expect(spawnChildRetryHint(sessionID: id, promptPath: "/dev/.claude/prompts/crow-prompt-x.md")
            == "Start it with: crow start-agent --session \(id) --prompt-file /dev/.claude/prompts/crow-prompt-x.md")
        let without = spawnChildRetryHint(sessionID: id, promptPath: nil)
        #expect(without.contains("crow start-agent --session \(id) --prompt "))
        #expect(!without.contains("--prompt-file"))
    }

    @Test func warningsAddUpInsteadOfReplacingEachOther() {
        var result: [String: JSONValue] = [:]
        ChildSpawnRunner.addWarning("Stop working there.", to: &result)
        ChildSpawnRunner.addWarning("Its agent didn't start.", to: &result)
        #expect(result["warning"] == .string("Stop working there. Its agent didn't start."))
    }
}
