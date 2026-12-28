import Foundation
import Testing
@testable import CrowEngine

/// crow#2020: `/crow-release` ships more files than any other bundled skill
/// (two helpers, a page template, three briefs, its references, generic
/// scripts and the bundled product profiles), so the Scaffolder installs them from one list.
/// Every file on it must land, in its subdirectory, with the helpers
/// executable and SKILL.md's agent placeholder expanded.
@Suite("Scaffolder release skill")
struct ScaffolderReleaseSkillTests {

    private static func makeTempDevRoot() throws -> String {
        let path = (NSTemporaryDirectory() as NSString)
            .appendingPathComponent("crow-2020-\(UUID().uuidString)")
        try FileManager.default.createDirectory(atPath: path, withIntermediateDirectories: true)
        return path
    }

    @Test func scaffoldInstallsEveryReleaseFile() throws {
        let devRoot = try Self.makeTempDevRoot()
        defer { try? FileManager.default.removeItem(atPath: devRoot) }

        _ = try Scaffolder(devRoot: devRoot).scaffold(workspaceNames: [])

        let skillDir = (devRoot as NSString).appendingPathComponent(".claude/skills/crow-release")
        let fm = FileManager.default
        for file in Scaffolder.releaseSkillFiles {
            let path = (skillDir as NSString).appendingPathComponent(file.path)
            #expect(fm.fileExists(atPath: path), "missing: \(file.path)")
            if file.executable {
                #expect(fm.isExecutableFile(atPath: path), "not executable: \(file.path)")
            }
        }
        let skill = try String(
            contentsOfFile: (skillDir as NSString).appendingPathComponent("SKILL.md"), encoding: .utf8)
        #expect(skill.hasPrefix("---\nname: crow-release\n"))
        #expect(!skill.contains("{{CROW_AGENT_DISPLAY_NAME}}"))
    }

    @Test func listNamesTheHelpersThePageAndTheCorveilProfile() {
        let paths = Scaffolder.releaseSkillFiles.map(\.path)
        #expect(paths.first == "SKILL.md")
        #expect(Set(paths).count == paths.count, "a file is listed twice")
        for required in ["release.sh", "tests.sh", "page.html", "case-brief.md", "chrome-brief.md",
                         "ticket-brief.md", "references/study.md", "references/testing.md",
                         "references/daily.md", "references/takeover.md", "profiles/corveil-corveil.md"] {
            #expect(paths.contains(required), "not installed: \(required)")
        }
        for test in ["release_test.sh", "tests_test.sh", "fake_crow.sh"] {
            #expect(!paths.contains(test), "a test script is installed: \(test)")
        }
        #expect(Scaffolder.releaseSkillFiles.filter(\.executable).map(\.path)
                == ["release.sh", "tests.sh", "scripts/bin/mktemp", "profiles/corveil-corveil/local_stack.sh",
                    "profiles/corveil-corveil/logs_insights.sh"])
    }

    /// Whichever source a lookup lands on (the repo copy, the bundled
    /// template, or the stub when neither is there), the page keeps its data
    /// marker, the skill its name, and the helper its shebang.
    @Test func everyLookupReturnsUsableContent() {
        let page = Scaffolder.bundledReleaseFile("page.html")
        #expect(page.contains("__RELEASE_DATA__"))
        let skill = Scaffolder.bundledReleaseFile("SKILL.md")
        #expect(skill.contains("name: crow-release"))
        for helper in ["release.sh", "tests.sh"] {
            #expect(Scaffolder.bundledReleaseFile(helper).hasPrefix("#!"))
        }
    }

    @Test func helpersArePreApproved() {
        let settings = Scaffolder.bundledSettings()
        for helper in ["release.sh", "tests.sh"] {
            #expect(settings.contains("Bash(bash .claude/skills/crow-release/\(helper) *)"))
            #expect(settings.contains("Bash(.claude/skills/crow-release/\(helper) *)"))
        }
    }
}
