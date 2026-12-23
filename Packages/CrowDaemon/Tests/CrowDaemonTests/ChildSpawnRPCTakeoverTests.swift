import CrowCore
import CrowEngine
import CrowIPC
import CrowPersistence
import Foundation
import Testing
@testable import CrowDaemon

/// `spawn-child` for a PR whose branch the parent has in another worktree,
/// run by someone other than the parent's agent (crow#1833): the Inbox's
/// **Spawn a child** passes `notify_takeover`, so crowd tells the parent's
/// agent about the takeover itself, and the spawn withdraws every session's
/// offer of the PR. Real git in a temp folder, a faked `gh`, no agent
/// runtime (ADR 0012).
@Suite("spawn-child RPC: a takeover the parent didn't run (crow#1833)")
@MainActor
final class ChildSpawnRPCTakeoverTests {
    let root: String
    let devRoot: String
    let workspaceDir: String
    let clone: String
    let side: String
    let appState = AppState()
    let store: JSONStore
    let parent: Session
    let other: Session
    nonisolated static let prURL = "https://github.com/acme/widgets/pull/7"
    var notices: [(sessionID: UUID, key: String, text: String)] = []

    init() async throws {
        let base = FileManager.default.temporaryDirectory.path
        let real = realpath(base, nil).map { pointer -> String in
            defer { free(pointer) }
            return String(cString: pointer)
        } ?? base
        root = "\(real)/crow-1833-takeover-\(UUID().uuidString)"
        devRoot = "\(root)/dev"
        workspaceDir = "\(devRoot)/Corveil"
        clone = "\(workspaceDir)/widgets"
        side = "\(workspaceDir)/widgets-side"
        let origin = "\(root)/origin/widgets.git"
        try FileManager.default.createDirectory(atPath: workspaceDir, withIntermediateDirectories: true)
        store = JSONStore(directory: URL(fileURLWithPath: "\(root)/store"))

        let seed = "\(root)/seed"
        try FileManager.default.createDirectory(atPath: seed, withIntermediateDirectories: true)
        try await Self.git(["init", "-q", "-b", "main"], seed)
        try "widgets\n".write(toFile: "\(seed)/README.md", atomically: true, encoding: .utf8)
        try await Self.git(["add", "README.md"], seed)
        try await Self.git(["commit", "-q", "-m", "first"], seed)
        try await Self.git(["checkout", "-q", "-b", "fix-upload"], seed)
        try "fix\n".write(toFile: "\(seed)/fix.txt", atomically: true, encoding: .utf8)
        try await Self.git(["add", "fix.txt"], seed)
        try await Self.git(["commit", "-q", "-m", "fix"], seed)
        try await Self.git(["init", "-q", "--bare", "-b", "main", origin], root)
        try await Self.git(["push", "-q", origin, "main", "fix-upload"], seed)
        try await Self.git(["clone", "-q", origin, clone], root)
        try await Self.git(["worktree", "add", "-q", side, "fix-upload"], clone)

        // The parent works in the clone, with the PR's branch in a second
        // worktree; another session was offered the same PR.
        parent = Session(name: "app-work", kind: .work, agentPermissionMode: "plan")
        other = Session(name: "other-work", kind: .work)
        appState.sessions = [parent, other]
        let rows = [
            SessionWorktree(
                sessionID: parent.id, repoName: "widgets", repoPath: clone, worktreePath: clone, branch: "main",
                isPrimary: true),
            SessionWorktree(
                sessionID: parent.id, repoName: "widgets", repoPath: clone, worktreePath: side, branch: "fix-upload"),
        ]
        appState.worktrees[parent.id] = rows
        let sessions = appState.sessions
        store.mutate { data in
            data.sessions = sessions
            data.worktrees = rows
        }
        for session in [parent, other] {
            appState.prOffers[session.id] = [SessionPROffer(
                sessionID: session.id, url: Self.prURL, number: 7, repo: "acme/widgets", branch: "fix-upload",
                reasons: [.worktree], since: Date())]
        }

        var config = AppConfig(workspaces: [WorkspaceInfo(name: "Corveil", alwaysInclude: ["acme/widgets"])])
        try ExperimentFlags.startTrial(.threadsChildren, now: Date(), in: &config)
        config.sdkRuntime = SDKRuntimeSettings(enabled: true, byKind: ["work": .sdk])
        try ConfigStore.saveConfig(config, devRoot: devRoot)
    }

    deinit { try? FileManager.default.removeItem(atPath: root) }

    @discardableResult
    private static func git(_ args: [String], _ cwd: String) async throws -> String {
        let quiet = ["-c", "user.name=Crow Test", "-c", "user.email=test@example.com", "-c", "commit.gpgsign=false",
                     "-c", "core.hooksPath=/dev/null"]
        switch await ChildSpawnIO.live().git(quiet + args, cwd) {
        case .success(let out): return out
        case .failure(let error): throw error
        }
    }

    private func handlers() -> [String: CommandRouter.Handler] {
        let live = ChildSpawnIO.live()
        let clonePath = clone
        let io = ChildSpawnIO(
            git: live.git,
            fetchPR: { slug, number in
                guard slug.lowercased() == "acme/widgets", number == 7 else {
                    return .failure(StartWorkIOError("no PR \(slug)#\(number)"))
                }
                return .success(ChildSpawnPR(
                    number: 7, state: "OPEN", title: "Fix the flaky upload", headRefName: "fix-upload",
                    isCrossRepository: false, url: Self.prURL))
            },
            listClones: { dir in
                guard FileManager.default.fileExists(atPath: "\(dir)/widgets") else { return [] }
                return [StartWorkClone(
                    name: "widgets", path: clonePath, remote: StartWorkRemote(host: "github.com", slug: "acme/widgets"))]
            },
            fileExists: live.fileExists,
            writeFile: live.writeFile)
        return makeChildSpawnHandlers(
            appState: appState, store: store, devRoot: devRoot, agentRuntime: nil, sessionService: nil, io: io,
            notifyAgent: { [weak self] id, key, text in
                self?.notices.append((id, key, text))
                return .sent
            })
    }

    private func spawn(notifyTakeover: Bool) async throws -> [String: JSONValue] {
        var params: [String: JSONValue] = [
            "parent_session_id": .string(parent.id.uuidString), "pr_url": .string(Self.prURL),
        ]
        if notifyTakeover { params["notify_takeover"] = .bool(true) }
        return try await handlers()["spawn-child"]!(params)
    }

    @Test func notifyTakeoverTellsTheParentsAgentAboutTheTakeover() async throws {
        let result = try await spawn(notifyTakeover: true)
        #expect(result["took_over_worktree"] == .bool(true))
        #expect(result["worktree_path"] == .string(side))
        #expect(result["parent_notice"] == .string("sent"))
        let notice = try #require(notices.first)
        #expect(notices.count == 1)
        #expect(notice.sessionID == parent.id)
        #expect(notice.text.contains(side) && notice.text.contains("Stop working there"))
        #expect(notice.text.contains(Self.prURL))
        // No runtime here: the child exists, its agent didn't start, and the
        // warning still carries both things the operator needs.
        #expect(result["agent_started"] == .bool(false))
        let warning = try #require(result["warning"]?.stringValue)
        #expect(warning.contains("Stop working there") && warning.contains("crow start-agent"))
    }

    @Test func theSpawnWithdrawsEverySessionsOfferOfThePR() async throws {
        #expect(appState.prOffers.count == 2)
        _ = try await spawn(notifyTakeover: true)
        #expect(appState.prOffers.isEmpty)
    }

    /// The parent's own agent ran it and reads the warning: no notice. (`crow
    /// spawn-child` sends `notify_takeover` only when `--parent` names another
    /// session than its own.)
    @Test func withoutNotifyTakeoverNothingIsSent() async throws {
        let result = try await spawn(notifyTakeover: false)
        #expect(result["took_over_worktree"] == .bool(true))
        #expect(result["parent_notice"] == nil)
        #expect(notices.isEmpty)
        #expect(appState.prOffers.isEmpty)
    }

    private func spawnOverMCP(callerSession: UUID?) async throws -> [String: JSONValue] {
        try await handlers()["spawn-child"]!([
            "parent_session_id": .string(parent.id.uuidString), "pr_url": .string(Self.prURL),
            MCPWriteOrigin.paramKey: MCPWriteOrigin(caller: .stdio(session: callerSession), tool: "spawn_child").json,
        ])
    }

    /// MCP `spawn_child` from another session (or a client that is no
    /// session) for this parent's PR: its agent is told, as for the CLI.
    @Test func anMCPSpawnForAnotherSessionTellsTheParentsAgent() async throws {
        let result = try await spawnOverMCP(callerSession: other.id)
        #expect(result["took_over_worktree"] == .bool(true))
        #expect(result["parent_notice"] == .string("sent"))
        #expect(notices.map(\.sessionID) == [parent.id])
    }

    @Test func anMCPSpawnByTheParentItselfSendsNoNotice() async throws {
        let result = try await spawnOverMCP(callerSession: parent.id)
        #expect(result["took_over_worktree"] == .bool(true))
        #expect(result["parent_notice"] == nil)
        #expect(notices.isEmpty)
    }
}
