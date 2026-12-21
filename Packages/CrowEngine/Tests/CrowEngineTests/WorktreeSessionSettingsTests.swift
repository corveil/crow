import CrowClaude
import CrowCore
import Foundation
import Testing
@testable import CrowEngine

/// crow#1823: a child's worktree gets what `/crow-workspace` writes into one.
/// `WorktreeSessionSettings` is a Swift port of `setup.sh`'s
/// `write_settings_local` and `install_commit_hook`; the SDK launch then adds
/// the gateway env (`ClaudeHookConfigWriter.writeGatewayEnv`). These tests pin
/// the port to the script: the hook byte for byte, and the settings file's
/// keys against what the script itself writes. Everything runs in a temp
/// folder with a fake gateway key (ADR 0012).
@Suite("Spawn child: worktree settings match setup.sh (crow#1823)")
final class WorktreeSessionSettingsTests {
    let root: String

    init() throws {
        let base = StartWorkCloneScan.realPath(FileManager.default.temporaryDirectory.path)
        root = "\(base)/crow-1823-settings-\(UUID().uuidString)"
        try FileManager.default.createDirectory(atPath: root, withIntermediateDirectories: true)
    }

    deinit { try? FileManager.default.removeItem(atPath: root) }

    /// `skills/crow-workspace/setup.sh`, found from this file.
    static let setupScript: String = {
        var url = URL(fileURLWithPath: #filePath)
        for _ in 0..<5 { url.deleteLastPathComponent() }
        return url.appendingPathComponent("skills/crow-workspace/setup.sh").path
    }()

    static let jqAvailable: Bool = {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/env")
        process.arguments = ["jq", "--version"]
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        do { try process.run() } catch { return false }
        process.waitUntilExit()
        return process.terminationStatus == 0
    }()

    private func git(_ args: [String], _ cwd: String) async throws -> String {
        switch await StartWorkProcess.output(["git"] + args, cwd: cwd) {
        case .success(let out): return out
        case .failure(let error): throw error
        }
    }

    private func readJSON(_ path: String) throws -> [String: Any] {
        let data = try Data(contentsOf: URL(fileURLWithPath: path))
        return try #require(try JSONSerialization.jsonObject(with: data) as? [String: Any])
    }

    // MARK: Hook

    @Test func theCommitHookIsByteIdenticalToSetupSh() throws {
        let script = try String(contentsOfFile: Self.setupScript, encoding: .utf8)
        let open = "cat > \"$hook_path\" <<'CROW_HOOK_EOF'\n"
        let start = try #require(script.range(of: open)).upperBound
        let end = try #require(script.range(of: "\nCROW_HOOK_EOF\n", range: start..<script.endIndex)).lowerBound
        #expect(String(script[start..<end]) == WorktreeSessionSettings.commitHookBody)
    }

    @Test func applyInstallsTheHookSoACommitCarriesTheSessionTrailer() async throws {
        let repo = "\(root)/repo"
        try FileManager.default.createDirectory(atPath: repo, withIntermediateDirectories: true)
        _ = try await git(["init", "-q", "-b", "main"], repo)
        let id = UUID()
        let context = WorktreeSessionSettings.Context(
            sessionID: id, sessionName: "widgets-bump", slug: "bump", branch: "feature/bump", repo: "widgets",
            workspace: "Corveil", worktreePath: repo)
        try await WorktreeSessionSettings.apply(
            context, workspace: nil, attribution: true, agentKind: .claudeCode,
            git: { args, cwd in await StartWorkProcess.output(["git"] + args, cwd: cwd) })

        let settingsPath = "\(repo)/.claude/settings.local.json"
        let mode = try FileManager.default.attributesOfItem(atPath: settingsPath)[.posixPermissions] as? Int
        #expect(mode == 0o600)
        let exclude = try String(contentsOfFile: "\(repo)/.git/info/exclude", encoding: .utf8)
        #expect(exclude.contains("\n.claude/settings.local.json\n"))

        try "x\n".write(toFile: "\(repo)/x.txt", atomically: true, encoding: .utf8)
        _ = try await git(["add", "x.txt"], repo)
        _ = try await git(
            ["-c", "user.name=Crow Test", "-c", "user.email=test@example.com", "-c", "commit.gpgsign=false",
             "commit", "-q", "-m", "Add x"], repo)
        let message = try await git(["log", "-1", "--format=%B"], repo)
        #expect(message.contains("Crow-Session: \(id.uuidString)"))
        #expect(message.contains("Co-Authored-By: Claude <noreply@anthropic.com>"))
    }

    @Test func attributionOffWritesNoTrailerAndRemovesTheHook() async throws {
        let repo = "\(root)/repo-off"
        try FileManager.default.createDirectory(atPath: repo, withIntermediateDirectories: true)
        _ = try await git(["init", "-q", "-b", "main"], repo)
        let git: WorktreeSessionSettings.Git = { args, cwd in await StartWorkProcess.output(["git"] + args, cwd: cwd) }
        let context = WorktreeSessionSettings.Context(
            sessionID: UUID(), sessionName: "s", slug: "s", branch: "b", repo: "r", workspace: "w", worktreePath: repo)
        try await WorktreeSessionSettings.apply(context, workspace: nil, attribution: true, agentKind: .claudeCode, git: git)
        #expect(FileManager.default.fileExists(atPath: "\(repo)/.git/hooks/prepare-commit-msg"))
        try await WorktreeSessionSettings.apply(context, workspace: nil, attribution: false, agentKind: .claudeCode, git: git)
        #expect(!FileManager.default.fileExists(atPath: "\(repo)/.git/hooks/prepare-commit-msg"))
        let settings = try readJSON("\(repo)/.claude/settings.local.json")
        // The earlier run's trailer stays, as jq's merge would leave it; the
        // env still names the session.
        #expect((settings["env"] as? [String: String])?["CROW_SESSION_ID"] == context.sessionID.uuidString)
    }

    // MARK: Settings parity

    /// Run `setup.sh`'s `write_settings_local` for a worktree in a workspace
    /// with a gateway and a `sessionEnv`, then the Swift writer plus the SDK
    /// launch's gateway env for the same session, and compare.
    @Test(.enabled(if: WorktreeSessionSettingsTests.jqAvailable, "needs jq, as setup.sh does"))
    func theSettingsFileMatchesWhatSetupShWrites() async throws {
        let devRoot = "\(root)/dev"
        let toolEnv = "\(root)/state/crow-claude-tool-env.sh"
        try FileManager.default.createDirectory(atPath: "\(devRoot)/.claude", withIntermediateDirectories: true)
        let workspace = WorkspaceInfo(
            name: "Corveil", sessionEnv: ["COORD_SESSION_NAME": "{{session_name}}", "STATIC_KEY": "fixed"],
            gateway: WorkspaceGateway(
                baseURL: "https://gateway.example.test", customHeaders: ["x-api-key": "sk-citadel-TESTTESTTEST"]))
        let config = AppConfig(workspaces: [workspace])
        let encoder = JSONEncoder()
        try encoder.encode(config).write(to: URL(fileURLWithPath: "\(devRoot)/.claude/config.json"))

        let id = UUID()
        let bashWorktree = "\(devRoot)/Corveil/widgets-bump"
        let swiftWorktree = "\(devRoot)/Corveil/widgets-bump-swift"
        for dir in [bashWorktree, swiftWorktree] {
            try FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
        }

        let script = """
            set -euo pipefail
            source "$1"
            DEV_ROOT="$2"; CROW_TOOL_ENV_SCRIPT="$3"; WORKSPACE=Corveil
            SESSION_ID="$4"; SESSION_NAME=widgets-bump; SLUG=bump; BRANCH=feature/bump; REPO=widgets
            TICKET_NUMBER=""; TICKET_URL=""; WORKTREE_PATH="$5"; AGENT_KIND=claude-code
            WS_GATEWAY_RESOLVED=false; WS_HAS_GATEWAY=false; WS_BASE_URL=""; WS_CUSTOM_HEADERS=""
            WS_SESSION_ENV=""; WS_SESSION_ENV_RESOLVED=false; CLI_SESSION_ENV=""
            write_settings_local >/dev/null 2>&1
            """
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/bash")
        process.arguments = ["-c", script, "bash", Self.setupScript, devRoot, toolEnv, id.uuidString, bashWorktree]
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        try process.run()
        process.waitUntilExit()
        #expect(process.terminationStatus == 0)

        let context = WorktreeSessionSettings.Context(
            sessionID: id, sessionName: "widgets-bump", slug: "bump", branch: "feature/bump", repo: "widgets",
            workspace: "Corveil", worktreePath: swiftWorktree)
        try WorktreeSessionSettings.writeSettings(
            context, sessionEnv: workspace.sessionEnv, attribution: true,
            agentDisplayName: CrowAttribution.agentDisplayName(for: .claudeCode))
        let gateway = try #require(workspace.gateway)
        let resolved = try #require(GatewayResolver.resolve(gateway, crowVersion: nil, resolveSecret: { _ in nil }))
        ClaudeHookConfigWriter.writeGatewayEnv(dirPath: swiftWorktree, resolved: resolved, toolEnvScriptPath: toolEnv)

        let bash = try readJSON("\(bashWorktree)/.claude/settings.local.json")
        let swift = try readJSON("\(swiftWorktree)/.claude/settings.local.json")
        #expect(Set(swift.keys) == Set(bash.keys))
        let bashEnv = try #require(bash["env"] as? [String: String])
        let swiftEnv = try #require(swift["env"] as? [String: String])
        #expect(Set(swiftEnv.keys) == Set(bashEnv.keys))
        // Values that don't depend on the gateway: the session's own.
        for key in ["CROW_SESSION_ID", "COORD_SESSION_NAME", "STATIC_KEY", "ANTHROPIC_BASE_URL", "CLAUDE_ENV_FILE"] {
            #expect(swiftEnv[key] == bashEnv[key], "\(key)")
        }
        #expect(swiftEnv["CROW_SESSION_ID"] == id.uuidString)
        #expect(swiftEnv["COORD_SESSION_NAME"] == "widgets-bump")
        let bashTrailer = (bash["attribution"] as? [String: String])?["commit"]
        let swiftTrailer = (swift["attribution"] as? [String: String])?["commit"]
        #expect(bashTrailer != nil)
        #expect(swiftTrailer == bashTrailer)
    }
}
