import Foundation
import Testing
@testable import CrowEngine

/// #1713: `crow-record-decisions` is the shared step the decision-page skills
/// (`/crow-backlog-brief`, `/crow-triage`, `/crow-release-review`) run after
/// they act, to record each decision in Corveil. It must land beside them,
/// with its helper executable, or the step they name has nothing to run.
@Suite("Scaffolder record-decisions skill")
struct ScaffolderRecordDecisionsSkillTests {

    private static func makeTempDevRoot() throws -> String {
        let path = (NSTemporaryDirectory() as NSString)
            .appendingPathComponent("crow-1713-\(UUID().uuidString)")
        try FileManager.default.createDirectory(atPath: path, withIntermediateDirectories: true)
        return path
    }

    @Test func scaffoldInstallsTheSkillAndItsHelper() throws {
        let devRoot = try Self.makeTempDevRoot()
        defer { try? FileManager.default.removeItem(atPath: devRoot) }

        _ = try Scaffolder(devRoot: devRoot).scaffold(workspaceNames: [])

        let skillDir = (devRoot as NSString).appendingPathComponent(".claude/skills/crow-record-decisions")
        let fm = FileManager.default
        for file in Scaffolder.recordDecisionsSkillFiles {
            let path = (skillDir as NSString).appendingPathComponent(file.path)
            #expect(fm.fileExists(atPath: path), "missing: \(file.path)")
            if file.executable {
                #expect(fm.isExecutableFile(atPath: path), "not executable: \(file.path)")
            }
        }
        let skill = try String(
            contentsOfFile: (skillDir as NSString).appendingPathComponent("SKILL.md"), encoding: .utf8)
        #expect(skill.hasPrefix("---\nname: crow-record-decisions\n"))
        #expect(!skill.contains("{{CROW_AGENT_DISPLAY_NAME}}"))
        #expect(!fm.fileExists(atPath: (skillDir as NSString).appendingPathComponent("record_test.sh")),
                "the test script is not installed")
    }

    @Test func helperIsPreApproved() {
        let settings = Scaffolder.bundledSettings()
        #expect(settings.contains("Bash(bash .claude/skills/crow-record-decisions/record.sh *)"))
    }

    /// Whichever source a lookup lands on, the skill keeps its name and the
    /// helper its shebang.
    @Test func everyLookupReturnsUsableContent() {
        #expect(Scaffolder.bundledRecordDecisionsFile("SKILL.md").contains("name: crow-record-decisions"))
        #expect(Scaffolder.bundledRecordDecisionsFile("record.sh").hasPrefix("#!"))
    }
}
