import Foundation
import Testing
@testable import CrowCore

/// crow#1989: the plugin that carries Crow's own skills into work, review and
/// job sessions. Temp folders only (ADR 0012).
@Suite("SessionSkills")
struct SessionSkillsTests {
    private func tempDir() throws -> String {
        let path = (NSTemporaryDirectory() as NSString).appendingPathComponent("session-skills-\(UUID().uuidString)")
        try FileManager.default.createDirectory(atPath: path, withIntermediateDirectories: true)
        return path
    }

    private let files = ["skills/crow-cli/SKILL.md": "cli", "skills/crow-cli/reference.md": "ref"]

    @Test func theManifestIsJSONNamingThePlugin() throws {
        let json = try #require(
            try JSONSerialization.jsonObject(with: Data(SessionSkills.manifest.utf8)) as? [String: String])
        #expect(json["name"] == SessionSkills.pluginName)
        #expect(json["description"]?.isEmpty == false)
    }

    @Test func aPluginIsNamedOnlyOnceInstalled() throws {
        let devRoot = try tempDir()
        defer { try? FileManager.default.removeItem(atPath: devRoot) }
        #expect(SessionSkills.installedPlugin(devRoot: nil) == nil)
        #expect(SessionSkills.installedPlugin(devRoot: "") == nil)
        #expect(SessionSkills.installedPlugin(devRoot: devRoot) == nil)
        let plugin = SessionSkills.pluginDirectory(devRoot: devRoot)
        try SessionSkills.install(files: files, at: plugin)
        #expect(SessionSkills.installedPlugin(devRoot: devRoot) == plugin)
        #expect(plugin == devRoot + "/.claude/session-plugin")
        #expect(try SessionSkills.files(at: plugin) == files)
    }

    /// A dropped skill goes, and so does anything Crow didn't write: a plugin
    /// can carry hooks.
    @Test func installingAgainLeavesExactlyTheWantedFiles() throws {
        let plugin = try tempDir()
        defer { try? FileManager.default.removeItem(atPath: plugin) }
        try SessionSkills.install(files: files, at: plugin)
        let fm = FileManager.default
        try fm.createDirectory(atPath: plugin + "/hooks/deep", withIntermediateDirectories: true)
        try "{}".write(toFile: plugin + "/hooks/hooks.json", atomically: true, encoding: .utf8)
        try "x".write(toFile: plugin + "/hooks/deep/x.sh", atomically: true, encoding: .utf8)

        try SessionSkills.install(files: ["skills/crow-cli/SKILL.md": "new"], at: plugin)
        #expect(try SessionSkills.files(at: plugin) == ["skills/crow-cli/SKILL.md": "new"])
        #expect(!fm.fileExists(atPath: plugin + "/hooks"))
        #expect(SessionSkills.isInstalled(at: plugin))
    }

    /// Running sessions read these files, so an unchanged one isn't rewritten.
    @Test func anUnchangedFileIsNotTouched() throws {
        let plugin = try tempDir()
        defer { try? FileManager.default.removeItem(atPath: plugin) }
        try SessionSkills.install(files: files, at: plugin)
        func inode() throws -> UInt64? {
            try FileManager.default.attributesOfItem(atPath: plugin + "/skills/crow-cli/SKILL.md")[.systemFileNumber] as? UInt64
        }
        let before = try inode()
        try SessionSkills.install(files: files, at: plugin)
        #expect(try inode() == before)
    }
}
