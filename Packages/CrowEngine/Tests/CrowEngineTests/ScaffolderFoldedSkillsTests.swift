import Foundation
import Testing
@testable import CrowEngine

/// crow#1985 folded 17 skills: what a scaffold installs in their place, and
/// what it takes away from a dev root an older build scaffolded.
@Suite("Scaffolder folded skills")
struct ScaffolderFoldedSkillsTests {

    private let fm = FileManager.default

    private func withDevRoot(_ body: (String) throws -> Void) throws {
        let path = (NSTemporaryDirectory() as NSString).appendingPathComponent("crow-1985-\(UUID().uuidString)")
        try fm.createDirectory(atPath: path, withIntermediateDirectories: true)
        defer { try? fm.removeItem(atPath: path) }
        try body(path)
    }

    private func scaffold(_ devRoot: String) throws {
        _ = try Scaffolder(devRoot: devRoot).scaffold(workspaceNames: [])
    }

    private func write(_ text: String, to path: String) throws {
        try fm.createDirectory(
            atPath: (path as NSString).deletingLastPathComponent, withIntermediateDirectories: true)
        try text.write(toFile: path, atomically: true, encoding: .utf8)
    }

    // MARK: - The decision-page reference

    /// #1713: the decision-page skills run its last section after they act. It
    /// must land beside them with its helper executable, or the step they name
    /// has nothing to run. It is not a skill, so it has no SKILL.md.
    @Test func installsTheDecisionPageReference() throws {
        try withDevRoot { devRoot in
            try scaffold(devRoot)
            let dir = "\(devRoot)/.claude/skills/crow-decision-pages"
            for file in Scaffolder.decisionPageFiles {
                let path = "\(dir)/\(file.path)"
                #expect(fm.fileExists(atPath: path), "missing: \(file.path)")
                if file.executable {
                    #expect(fm.isExecutableFile(atPath: path), "not executable: \(file.path)")
                }
            }
            #expect(!fm.fileExists(atPath: "\(dir)/SKILL.md"))
            #expect(!fm.fileExists(atPath: "\(dir)/record_test.sh"), "the test script is not installed")
        }
    }

    @Test func helperIsPreApproved() {
        #expect(Scaffolder.bundledSettings()
            .contains("Bash(bash .claude/skills/crow-decision-pages/record.sh *)"))
    }

    /// Whichever source a lookup lands on, in a test usually the stub.
    @Test func everyReferenceLookupReturnsUsableContent() {
        #expect(Scaffolder.bundledDecisionPageFile("REFERENCE.md").hasPrefix("# Crow decision pages"))
        #expect(Scaffolder.bundledDecisionPageFile("record.sh").hasPrefix("#!"))
    }

    // MARK: - Retired skills

    @Test func removesWhatAnOlderBuildInstalled() throws {
        try withDevRoot { devRoot in
            let skills = "\(devRoot)/.claude/skills"
            for skill in Scaffolder.retiredSkills {
                for file in skill.files { try write("old", to: "\(skills)/\(skill.name)/\(file)") }
            }
            try scaffold(devRoot)
            for skill in Scaffolder.retiredSkills {
                #expect(!fm.fileExists(atPath: "\(skills)/\(skill.name)"), "\(skill.name) is still installed")
            }
            // Its script wasn't there, so nothing is left in its place either.
            #expect(!fm.fileExists(atPath: "\(skills)/crow-ci-queue/queue.sh"))
            #expect(fm.fileExists(atPath: "\(skills)/crow-workspace/SKILL.md"))
        }
    }

    /// A Manager in the middle of `crow-ci-queue` runs `queue.sh` for its next
    /// step, and is told to stop there (crow#1983). On every launch: an upgrade
    /// doesn't end the session.
    @Test func aSessionStillRunningTheQueueSkillIsToldToStop() throws {
        try withDevRoot { devRoot in
            let dir = "\(devRoot)/.claude/skills/crow-ci-queue"
            try write("old", to: "\(dir)/SKILL.md")
            try write("#!/bin/bash\necho old", to: "\(dir)/queue.sh")
            for _ in 0..<2 {
                try scaffold(devRoot)
                #expect(!fm.fileExists(atPath: "\(dir)/SKILL.md"))
                for step in ["status", "normalize", "advance", "watch"] {
                    let process = Process()
                    process.executableURL = URL(fileURLWithPath: "\(dir)/queue.sh")
                    process.arguments = [step, "--repo", "o/r"]
                    let pipe = Pipe()
                    process.standardOutput = pipe
                    try process.run()
                    let output = pipe.fileHandleForReading.readDataToEndOfFile()
                    process.waitUntilExit()
                    #expect(process.terminationStatus == 2)
                    let answer = try #require(JSONSerialization.jsonObject(with: output) as? [String: Any])
                    #expect(answer["status"] as? String == "error")
                    #expect((answer["message"] as? String)?.contains("Stop now") == true)
                }
            }
        }
    }

    /// Only Crow's own files go. A file the operator added keeps its folder.
    @Test func keepsTheOperatorsFiles() throws {
        try withDevRoot { devRoot in
            let dir = "\(devRoot)/.claude/skills/crow-create-ticket"
            try write("old", to: "\(dir)/SKILL.md")
            try write("mine", to: "\(dir)/notes.md")
            try scaffold(devRoot)
            #expect(!fm.fileExists(atPath: "\(dir)/SKILL.md"))
            #expect(try String(contentsOfFile: "\(dir)/notes.md", encoding: .utf8) == "mine")
        }
    }

    /// crow#2020: `crow-release-test` had subfolders. An empty one goes, and one
    /// that still holds the operator's file stays, with that file.
    @Test func keepsTheOperatorsFilesInASubfolder() throws {
        try withDevRoot { devRoot in
            let dir = "\(devRoot)/.claude/skills/crow-release-test"
            let retired = try #require(Scaffolder.retiredSkills.first { $0.name == "crow-release-test" })
            for file in retired.files { try write("old", to: "\(dir)/\(file)") }
            try write("mine", to: "\(dir)/profiles/acme-api.md")
            try scaffold(devRoot)
            #expect(try String(contentsOfFile: "\(dir)/profiles/acme-api.md", encoding: .utf8) == "mine")
            #expect(try fm.contentsOfDirectory(atPath: dir) == ["profiles"])
            #expect(try fm.contentsOfDirectory(atPath: "\(dir)/profiles") == ["acme-api.md"])
        }
    }

    /// A folder is empty only once the ones inside it are gone.
    @Test func retiredFoldersAreDeepestFirst() throws {
        let retired = try #require(Scaffolder.retiredSkills.first { $0.name == "crow-release-test" })
        #expect(retired.folders == ["scripts/bin", "profiles/corveil-corveil", "scripts", "references", "profiles"])
    }

    /// A symlink is the operator's own copy: neither it nor its target changes.
    @Test func leavesASymlinkedSkillAlone() throws {
        try withDevRoot { devRoot in
            let own = "\(devRoot)/my-skill"
            try write("mine", to: "\(own)/SKILL.md")
            let link = "\(devRoot)/.claude/skills/crow-modernize"
            try fm.createDirectory(atPath: "\(devRoot)/.claude/skills", withIntermediateDirectories: true)
            try fm.createSymbolicLink(atPath: link, withDestinationPath: own)
            try scaffold(devRoot)
            #expect(try fm.destinationOfSymbolicLink(atPath: link) == own)
            #expect(try String(contentsOfFile: "\(own)/SKILL.md", encoding: .utf8) == "mine")
        }
    }

    /// The same for a folder in it, however deep: Crow's file names behind the
    /// link are the operator's files.
    @Test(arguments: ["profiles", "profiles/corveil-corveil"])
    func leavesASymlinkedSubfolderAlone(_ folder: String) throws {
        try withDevRoot { devRoot in
            let dir = "\(devRoot)/.claude/skills/crow-release-test", own = "\(devRoot)/mine"
            let retired = try #require(Scaffolder.retiredSkills.first { $0.name == "crow-release-test" })
            let behind = retired.files.filter { $0.hasPrefix(folder + "/") }
            #expect(!behind.isEmpty)
            for file in retired.files where !behind.contains(file) { try write("old", to: "\(dir)/\(file)") }
            for file in behind { try write("mine", to: "\(own)/\(file.dropFirst(folder.count + 1))") }
            let link = "\(dir)/\(folder)"
            try? fm.removeItem(atPath: link)
            try fm.createDirectory(
                atPath: (link as NSString).deletingLastPathComponent, withIntermediateDirectories: true)
            try fm.createSymbolicLink(atPath: link, withDestinationPath: own)
            try scaffold(devRoot)
            #expect(try fm.destinationOfSymbolicLink(atPath: link) == own)
            for file in behind {
                #expect(try String(contentsOfFile: "\(own)/\(file.dropFirst(folder.count + 1))", encoding: .utf8) == "mine")
            }
            #expect(try fm.contentsOfDirectory(atPath: dir) == ["profiles"])
        }
    }

    /// An old name someone types still leads somewhere, and the model never
    /// sees it in its skill list.
    @Test func everyRetiredNameKeepsACommand() throws {
        try withDevRoot { devRoot in
            try scaffold(devRoot)
            for skill in Scaffolder.retiredSkills {
                let text = try String(
                    contentsOfFile: "\(devRoot)/.claude/commands/\(skill.name).md", encoding: .utf8)
                #expect(text.contains("disable-model-invocation: true"), "\(skill.name)")
                #expect(text.contains("$ARGUMENTS"), "\(skill.name)")
            }
        }
        #expect(Scaffolder.retiredSkills.map(\.name)
            == ["crow-batch-workspace", "crow-create-ticket", "crow-modernize", "crow-record-decisions",
                "crow-ci-queue", "crow-release-review", "crow-release-test"])
    }

    /// A second launch, with nothing left to remove, changes nothing.
    @Test func scaffoldingTwiceIsFine() throws {
        try withDevRoot { devRoot in
            try scaffold(devRoot)
            try scaffold(devRoot)
            #expect(fm.fileExists(atPath: "\(devRoot)/.claude/skills/crow-catch-up/SKILL.md"))
        }
    }
}
