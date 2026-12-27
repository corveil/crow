import CrowCore
import Foundation
import Testing
@testable import CrowEngine

/// crow#1989: what the scaffold puts in the plugin a work, review or job
/// session loads, and what the shared context says about skills.
@Suite("Session skills scaffold")
struct SessionSkillsScaffoldTests {
    private static func scaffolded(_ body: (String) throws -> Void) throws {
        let devRoot = (NSTemporaryDirectory() as NSString).appendingPathComponent("crow-1989-\(UUID().uuidString)")
        try FileManager.default.createDirectory(atPath: devRoot, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(atPath: devRoot) }
        _ = try Scaffolder(devRoot: devRoot).scaffold(workspaceNames: [])
        try body(devRoot)
    }

    private static func skillNames(in directory: String) throws -> Set<String> {
        Set(try FileManager.default.contentsOfDirectory(atPath: directory).filter {
            FileManager.default.fileExists(atPath: "\(directory)/\($0)/SKILL.md")
        })
    }

    @Test func thePluginHoldsExactlyTheSessionSkills() throws {
        try Self.scaffolded { devRoot in
            let plugin = try #require(SessionSkills.installedPlugin(devRoot: devRoot))
            #expect(try Self.skillNames(in: plugin + "/skills") == Set(SessionSkills.names))
            for name in SessionSkills.names {
                let text = try String(contentsOfFile: "\(plugin)/skills/\(name)/SKILL.md", encoding: .utf8)
                #expect(text.hasPrefix("---\nname: \(name)\n"), "\(name)")
            }
            let reference = try String(contentsOfFile: plugin + "/skills/crow-cli/reference.md", encoding: .utf8)
            #expect(reference == ManagerContext.cliReference())
        }
    }

    /// The skills have to work from the plugin's folder: nothing left to fill
    /// in, and no file named by its place in the Manager's `.claude/skills/`,
    /// which a worktree doesn't have.
    @Test func aSessionSkillNamesNoPathOfTheManagers() throws {
        try Self.scaffolded { devRoot in
            let plugin = SessionSkills.pluginDirectory(devRoot: devRoot)
            for name in SessionSkills.names {
                let text = try String(contentsOfFile: "\(plugin)/skills/\(name)/SKILL.md", encoding: .utf8)
                for marker in ["{{", "CLAUDE_SKILL_DIR", ".claude/skills/"] {
                    #expect(!text.contains(marker), "\(name) has \(marker)")
                }
            }
        }
    }

    /// Every session loads the context, so it names a Manager's skill only
    /// under the heading that says those are the Manager's.
    @Test func theContextNamesManagerSkillsOnlyUnderManagersOnly() throws {
        try Self.scaffolded { devRoot in
            let context = Scaffolder.bundledCLAUDEMD()
            let start = try #require(context.range(of: "\n### Managers only\n"))
            let end = try #require(context.range(of: "\n## ", range: start.upperBound..<context.endIndex))
            let managers = context[start.upperBound..<end.lowerBound]
            let shared = context[..<start.lowerBound] + context[end.lowerBound...]
            #expect(managers.contains("A work, review or job session doesn't have these skills"))

            let forSessions = Set(SessionSkills.names).union(["crow-review-pr"])
            for name in forSessions { #expect(shared.contains("`\(name)`"), "\(name)") }
            let managerOnly = try Self.skillNames(in: devRoot + "/.claude/skills").subtracting(forSessions)
            #expect(managerOnly.contains("crow-workspace"))
            for name in managerOnly {
                #expect(!shared.contains(name), "\(name) is named outside Managers only")
                #expect(managers.contains("`\(name)`"), "\(name) is missing from Managers only")
            }
        }
    }
}
