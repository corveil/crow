import Foundation
import Testing
@testable import CrowCore

// MARK: - Skills name their files through ${CLAUDE_SKILL_DIR} (CROW-1814)
//
// The repo's skills load two ways: scaffolded by Crow into
// `{devRoot}/.claude/skills/`, and straight from the repo as the
// `corveil-stack` Claude Code plugin. These pin both: the source names no
// dev-root path, and what Crow writes still names exactly the paths
// `settings.json` pre-approves.

private func repoRoot() throws -> URL {
    var dir = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
    for _ in 0..<10 {
        if FileManager.default.fileExists(atPath: dir.appendingPathComponent("skills/crow-workspace/SKILL.md").path) {
            return dir
        }
        dir = dir.deletingLastPathComponent()
    }
    throw CocoaError(.fileNoSuchFile)
}

/// Every bundled skill directory that has a `SKILL.md`.
private func bundledSkills() throws -> [(name: String, body: String)] {
    let skills = try repoRoot().appendingPathComponent("skills")
    return try FileManager.default.contentsOfDirectory(atPath: skills.path).sorted().compactMap { name in
        let file = skills.appendingPathComponent(name).appendingPathComponent("SKILL.md")
        guard let body = try? String(contentsOf: file, encoding: .utf8) else { return nil }
        return (name, body)
    }
}

private func matches(_ pattern: String, in text: String) throws -> [String] {
    let regex = try NSRegularExpression(pattern: pattern)
    return regex.matches(in: text, range: NSRange(text.startIndex..., in: text)).compactMap {
        Range($0.range(at: 1), in: text).map { String(text[$0]) }
    }
}

@Suite("SkillDirectory")
struct SkillDirectoryTests {

    @Test func ownFilesBecomeTheSkillsScaffoldedPath() {
        let body = "Run `bash ${CLAUDE_SKILL_DIR}/triage.sh build`. `S` is `${CLAUDE_SKILL_DIR}`."
        #expect(SkillDirectory.expand(body, skill: "crow-triage")
            == "Run `bash .claude/skills/crow-triage/triage.sh build`. `S` is `.claude/skills/crow-triage`.")
    }

    @Test func aSiblingsFilesBecomeTheSiblingsScaffoldedPath() {
        let body = "${CLAUDE_SKILL_DIR}/../crow-workspace/setup.sh \\"
        #expect(SkillDirectory.expand(body, skill: "crow-cascade-epic") == ".claude/skills/crow-workspace/setup.sh \\")
    }

    @Test func expandIsIdempotent() {
        let once = SkillDirectory.expand("bash ${CLAUDE_SKILL_DIR}/queue.sh status", skill: "crow-ci-queue")
        #expect(SkillDirectory.expand(once, skill: "crow-ci-queue") == once)
        #expect(SkillDirectory.expand("no variable here", skill: "crow-ci-queue") == "no variable here")
    }

    /// The source is plugin-safe: no skill names a dev-root skill path. A
    /// plugin install has no `.claude/skills/` to find them in.
    @Test func noSkillHardCodesAScaffoldedSkillPath() throws {
        let skills = try bundledSkills()
        #expect(skills.count >= 12)
        let names = skills.map(\.name) + ["crow-attribution", "crow-decision-pages"]
        for skill in skills {
            for name in names {
                #expect(!skill.body.contains(".claude/skills/\(name)/"),
                        "\(skill.name)/SKILL.md hard-codes .claude/skills/\(name)/; use ${CLAUDE_SKILL_DIR}")
            }
        }
    }

    /// What Crow writes leaves no variable behind, and every skill file it
    /// names exists: a typo in a `${CLAUDE_SKILL_DIR}/../<sibling>/` path
    /// would otherwise reach both installs.
    @Test func scaffoldedSkillsNameOnlyFilesThatExist() throws {
        let root = try repoRoot()
        for skill in try bundledSkills() {
            let rendered = SkillDirectory.expand(skill.body, skill: skill.name)
            #expect(!rendered.contains(SkillDirectory.variable), "\(skill.name)")
            for path in try matches(#"\.claude/skills/([a-z-]+/[A-Za-z0-9_./-]*[A-Za-z0-9_])"#, in: rendered)
            where path.contains(".") || path.hasSuffix("/scripts") {
                let file = root.appendingPathComponent("skills").appendingPathComponent(path)
                #expect(FileManager.default.fileExists(atPath: file.path),
                        "\(skill.name)/SKILL.md names .claude/skills/\(path), which skills/ doesn't ship")
            }
        }
    }

    /// Every helper a scaffolded skill runs with `bash .claude/skills/…` is one
    /// `settings.json` pre-approves, so moving the source to
    /// `${CLAUDE_SKILL_DIR}` costs a Crow install no permission prompt.
    @Test func scaffoldedHelperCommandsArePreApproved() throws {
        let settings = try String(contentsOf: try repoRoot().appendingPathComponent("settings.json"), encoding: .utf8)
        var checked = 0
        for skill in try bundledSkills() {
            let rendered = SkillDirectory.expand(skill.body, skill: skill.name)
            for script in try matches(#"(?m)(?:bash |^)(\.claude/skills/[a-z-]+/[a-z_-]+\.sh) "#, in: rendered) {
                checked += 1
                #expect(settings.contains("\"Bash(bash \(script) *)\"") || settings.contains("\"Bash(\(script) *)\""),
                        "\(skill.name): `\(script)` is not pre-approved in settings.json")
            }
        }
        #expect(checked > 20)
    }
}

@Suite("SkillRegion")
struct SkillRegionTests {
    let region = SkillRegion(name: "example")

    @Test func contentIsTheTextBetweenTheMarkers() {
        let body = "a\n<!-- crow:example -->\nline 1\nline 2\n<!-- /crow:example -->\nb\n"
        #expect(region.content(in: body) == "line 1\nline 2")
    }

    @Test func replaceSwapsTheWholeRegionAndKeepsTheNewlineAfterIt() {
        let body = "a\n<!-- crow:example -->\ndefault\n<!-- /crow:example -->\nb\n"
        #expect(region.replace(in: body, with: "rendered") == "a\nrendered\nb\n")
    }

    @Test func replaceHandlesEveryRegionAndIsIdempotent() {
        let body = "<!-- crow:example -->\nx\n<!-- /crow:example -->\n-\n<!-- crow:example -->\ny\n<!-- /crow:example -->"
        let once = region.replace(in: body, with: "R")
        #expect(once == "R\n-\nR")
        #expect(region.replace(in: once, with: "other") == once)
    }

    @Test func anUnclosedRegionIsLeftAlone() {
        let body = "<!-- crow:example -->\nno close\n"
        #expect(region.content(in: body) == nil)
        #expect(region.replace(in: body, with: "R") == body)
    }

    @Test func anotherRegionIsLeftAlone() {
        let body = "<!-- crow:other -->\nx\n<!-- /crow:other -->\n"
        #expect(region.replace(in: body, with: "R") == body)
    }
}
