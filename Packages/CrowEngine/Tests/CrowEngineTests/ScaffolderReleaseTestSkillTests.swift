import Foundation
import Testing
@testable import CrowEngine

/// CROW-1724: `/crow-release-test` ships more files than any other bundled
/// skill (a helper, a page template, three briefs, generic scripts and the
/// bundled product profiles), so the Scaffolder installs them from one list.
/// Every file on it must land, in its subdirectory, with the helpers
/// executable and SKILL.md's agent placeholder expanded.
@Suite("Scaffolder release-test skill")
struct ScaffolderReleaseTestSkillTests {

    private static func makeTempDevRoot() throws -> String {
        let path = (NSTemporaryDirectory() as NSString)
            .appendingPathComponent("crow-1724-\(UUID().uuidString)")
        try FileManager.default.createDirectory(atPath: path, withIntermediateDirectories: true)
        return path
    }

    @Test func scaffoldInstallsEveryReleaseTestFile() throws {
        let devRoot = try Self.makeTempDevRoot()
        defer { try? FileManager.default.removeItem(atPath: devRoot) }

        _ = try Scaffolder(devRoot: devRoot).scaffold(workspaceNames: [])

        let skillDir = (devRoot as NSString).appendingPathComponent(".claude/skills/crow-release-test")
        let fm = FileManager.default
        for file in Scaffolder.releaseTestSkillFiles {
            let path = (skillDir as NSString).appendingPathComponent(file.path)
            #expect(fm.fileExists(atPath: path), "missing: \(file.path)")
            if file.executable {
                #expect(fm.isExecutableFile(atPath: path), "not executable: \(file.path)")
            }
        }
        let skill = try String(
            contentsOfFile: (skillDir as NSString).appendingPathComponent("SKILL.md"), encoding: .utf8)
        #expect(skill.hasPrefix("---\nname: crow-release-test\n"))
        #expect(!skill.contains("{{CROW_AGENT_DISPLAY_NAME}}"))
    }

    @Test func listNamesTheHelperThePageAndTheCorveilProfile() {
        let paths = Scaffolder.releaseTestSkillFiles.map(\.path)
        #expect(paths.first == "SKILL.md")
        #expect(Set(paths).count == paths.count, "a file is listed twice")
        for required in ["release-test.sh", "page.html", "case-brief.md", "chrome-brief.md",
                         "ticket-brief.md", "profiles/corveil-corveil.md"] {
            #expect(paths.contains(required), "not installed: \(required)")
        }
        #expect(!paths.contains("release_test_test.sh"), "the test script is not installed")
        #expect(Scaffolder.releaseTestSkillFiles.filter(\.executable).map(\.path)
                == ["release-test.sh", "scripts/bin/mktemp", "profiles/corveil-corveil/local_stack.sh",
                    "profiles/corveil-corveil/logs_insights.sh"])
    }

    /// Whichever source a lookup lands on (the repo copy, the bundled
    /// template, or the stub when neither is there), the page keeps its data
    /// marker, the skill its name, and the helper its shebang.
    @Test func everyLookupReturnsUsableContent() {
        let page = Scaffolder.bundledReleaseTestFile("page.html")
        #expect(page.contains("__RELEASE_TEST_DATA__"))
        let skill = Scaffolder.bundledReleaseTestFile("SKILL.md")
        #expect(skill.contains("name: crow-release-test"))
        #expect(Scaffolder.bundledReleaseTestFile("release-test.sh").hasPrefix("#!"))
    }
}
