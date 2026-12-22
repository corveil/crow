import Foundation
import Testing
@testable import CrowCodex
@testable import CrowCore

/// crow#1872: the files outside a worktree that a Codex session needs, written
/// the same way for a terminal launch (crowd's boot scaffold) and an SDK
/// runner's launch preparation. Temp folders only (ADR 0012).
@Suite("CodexSharedSetup")
struct CodexSharedSetupTests {
    private func tempDir() throws -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("codex-shared-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    private func claudeJSON(in dir: URL) throws -> String {
        let path = dir.appendingPathComponent("claude.json").path
        let root: [String: Any] = ["mcpServers": ["jira": ["command": "npx", "args": ["-y", "jira-mcp"]]]]
        try JSONSerialization.data(withJSONObject: root).write(to: URL(fileURLWithPath: path))
        return path
    }

    @Test("writes AGENTS.md, turns hooks on and mirrors MCP servers, and runs again without duplicating any")
    func installsEveryStep() throws {
        let dir = try tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let devRoot = dir.appendingPathComponent("dev").path
        let codexHome = dir.appendingPathComponent("codex-home").path
        try FileManager.default.createDirectory(atPath: devRoot, withIntermediateDirectories: true)
        let claude = try claudeJSON(in: dir)

        var steps: [String] = []
        let added = CodexSharedSetup.install(
            devRoot: devRoot, codexHome: codexHome, mirrorClaudeMCP: true, claudeJSONPath: claude,
            attempt: { label, body in
                steps.append(label)
                try? body()
            })
        #expect(steps == ["Codex scaffold", "Codex config.toml", "Codex MCP mirror"])
        #expect(added == ["jira"])
        #expect(FileManager.default.fileExists(atPath: devRoot + "/AGENTS.md"))
        let toml = try String(contentsOfFile: codexHome + "/config.toml", encoding: .utf8)
        #expect(toml.contains("hooks = true"))
        #expect(toml.contains("[mcp_servers.jira]"))
        let line = try #require(CodexSharedSetup.mirrorLogLine(added: added, codexHome: codexHome))
        #expect(line.contains("added 1 server(s) [jira]"))

        // The SDK launch path runs it again for every runner: nothing new.
        let again = CodexSharedSetup.install(
            devRoot: devRoot, codexHome: codexHome, mirrorClaudeMCP: true, claudeJSONPath: claude,
            attempt: { _, body in try? body() })
        #expect(again.isEmpty)
        #expect(CodexSharedSetup.mirrorLogLine(added: again, codexHome: codexHome) == nil)
        let after = try String(contentsOfFile: codexHome + "/config.toml", encoding: .utf8)
        #expect(after == toml)
    }

    @Test("mirroring off and no dev root skip their steps; a failing step doesn't stop the rest")
    func skipsAndContinues() throws {
        let dir = try tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let codexHome = dir.appendingPathComponent("codex-home").path
        let claude = try claudeJSON(in: dir)
        var steps: [String] = []
        let added = CodexSharedSetup.install(
            devRoot: nil, codexHome: codexHome, mirrorClaudeMCP: false, claudeJSONPath: claude,
            attempt: { label, body in
                steps.append(label)
                try? body()
            })
        #expect(steps == ["Codex config.toml"])
        #expect(added.isEmpty)
        let toml = try String(contentsOfFile: codexHome + "/config.toml", encoding: .utf8)
        #expect(!toml.contains("mcp_servers"))

        // A codex home that is a file: config.toml can't be written, and the
        // mirror is still attempted.
        let blocked = dir.appendingPathComponent("blocked").path
        FileManager.default.createFile(atPath: blocked, contents: Data())
        var failed: [String] = []
        CodexSharedSetup.install(
            devRoot: nil, codexHome: blocked, mirrorClaudeMCP: true, claudeJSONPath: claude,
            attempt: { label, body in
                do { try body() } catch { failed.append(label) }
            })
        #expect(failed == ["Codex config.toml", "Codex MCP mirror"])
    }
}
