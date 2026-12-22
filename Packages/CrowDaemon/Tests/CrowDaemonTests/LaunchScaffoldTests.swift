import CrowCore
import Foundation
import Testing
@testable import CrowDaemon

/// Regression coverage for #766: the per-launch dev-root scaffold was lost when
/// `AppDelegate` was deleted (`eb7a489`), so a fresh install brought up a Manager
/// with an empty `{devRoot}/.claude/skills/` and no knowledge of
/// `/crow-workspace`. `LaunchScaffold.run` is the daemon-side replacement,
/// called from `CrowDaemon.run` before `startBoardPoll` ensures the Manager.
@Suite("LaunchScaffold — per-launch dev-root scaffold")
struct LaunchScaffoldTests {

    private static func makeTempDevRoot() throws -> String {
        let unique = "crow-766-\(UUID().uuidString)"
        let path = (NSTemporaryDirectory() as NSString).appendingPathComponent(unique)
        try FileManager.default.createDirectory(atPath: path, withIntermediateDirectories: true)
        return path
    }

    /// Every bundled skill file the Manager relies on, relative to `.claude/`.
    private static let expectedSkillFiles = [
        "skills/crow-workspace/SKILL.md",
        "skills/crow-workspace/setup.sh",
        "skills/crow-review-pr/SKILL.md",
        "skills/crow-batch-workspace/SKILL.md",
        "skills/crow-create-ticket/SKILL.md",
        "skills/crow-cascade-epic/SKILL.md",
        "skills/crow-cascade-epic/cascade.sh",
        "skills/crow-triage/SKILL.md",
        "skills/crow-triage/page.html",
        "skills/crow-triage/triage.sh",
        "skills/crow-ci-queue/SKILL.md",
        "skills/crow-ci-queue/queue.sh",
        "skills/crow-backlog-brief/SKILL.md",
        "skills/crow-backlog-brief/page.html",
        "skills/crow-backlog-brief/brief.sh",
        "skills/crow-release-review/SKILL.md",
        "skills/crow-release-review/page.html",
        "skills/crow-release-review/release.sh",
        "skills/crow-control-room/SKILL.md",
        "skills/crow-control-room/page.html",
        "skills/crow-control-room/control-room.sh",
        "skills/crow-diagnose/SKILL.md",
        "skills/crow-diagnose/diagnose.sh",
        "skills/crow-release-test/SKILL.md",
        "skills/crow-release-test/release-test.sh",
        "skills/crow-release-test/page.html",
        "skills/crow-release-test/case-brief.md",
        "skills/crow-release-test/chrome-brief.md",
        "skills/crow-release-test/ticket-brief.md",
        "skills/crow-release-test/release.example.json",
        "skills/crow-release-test/references/gotchas.md",
        "skills/crow-release-test/scripts/public_checks.py",
        "skills/crow-release-test/scripts/pw_harness.cjs",
        "skills/crow-release-test/scripts/bin/mktemp",
        "skills/crow-release-test/profiles/corveil-corveil.md",
        "skills/crow-release-test/profiles/corveil-corveil/api.py",
        "skills/crow-release-test/profiles/corveil-corveil/testobjs.py",
        "skills/crow-release-test/profiles/corveil-corveil/mcp_client.py",
        "skills/crow-release-test/profiles/corveil-corveil/workers.py",
        "skills/crow-release-test/profiles/corveil-corveil/local_stack.sh",
        "skills/crow-release-test/profiles/corveil-corveil/logs_insights.sh",
        "skills/crow-record-decisions/SKILL.md",
        "skills/crow-record-decisions/record.sh",
        "skills/my-follow-ups/SKILL.md",
        "skills/my-follow-ups/page.html",
        "skills/my-follow-ups/intake.sh",
        "skills/crow-show-image/SKILL.md",
        "skills/crow-modernize/SKILL.md",
        "skills/crow-catch-up/SKILL.md",
        "skills/crow-attribution/FOOTER.md",
    ]

    @Test func configuredDevRootGetsSkillsAndClaudeMD() throws {
        let devRoot = try Self.makeTempDevRoot()
        defer { try? FileManager.default.removeItem(atPath: devRoot) }
        // Fresh install shape: the dev root exists but `.claude/` does not.
        let claudeDir = (devRoot as NSString).appendingPathComponent(".claude")

        LaunchScaffold.run(devRoot: devRoot, configured: true)

        let fm = FileManager.default
        for relative in Self.expectedSkillFiles {
            let path = (claudeDir as NSString).appendingPathComponent(relative)
            #expect(fm.fileExists(atPath: path), "missing bundled skill file: \(relative)")
        }
        #expect(fm.fileExists(atPath: (claudeDir as NSString).appendingPathComponent("CLAUDE.md")))
        #expect(fm.fileExists(atPath: (claudeDir as NSString).appendingPathComponent("settings.local.json")))
        #expect(fm.fileExists(atPath: (claudeDir as NSString).appendingPathComponent("commands/crow-image.md")))
        // The `.claude/bin` PATH-precedence anchor is materialized too. Only the
        // directory is asserted here: which links land inside depends on
        // `defaults.binaries` and on `ClaudeHookConfigWriter.appCrowBinary()`
        // resolving in the host process, and the link contents are already
        // covered with an injected binary by `ScaffolderBinarySymlinkTests`.
        var isDirectory: ObjCBool = false
        #expect(fm.fileExists(
            atPath: (claudeDir as NSString).appendingPathComponent("bin"),
            isDirectory: &isDirectory))
        #expect(isDirectory.boolValue)
    }

    /// The upgrade case: an existing dev root whose skills are stale must be
    /// refreshed to the latest bundled version, not left alone.
    @Test func staleSkillsAreRefreshed() throws {
        let devRoot = try Self.makeTempDevRoot()
        defer { try? FileManager.default.removeItem(atPath: devRoot) }
        let skillPath = (devRoot as NSString)
            .appendingPathComponent(".claude/skills/crow-workspace/SKILL.md")
        try FileManager.default.createDirectory(
            atPath: (skillPath as NSString).deletingLastPathComponent,
            withIntermediateDirectories: true)
        try "# stale from an older Crow\n".write(toFile: skillPath, atomically: true, encoding: .utf8)

        LaunchScaffold.run(devRoot: devRoot, configured: true)

        let refreshed = try String(contentsOfFile: skillPath, encoding: .utf8)
        #expect(!refreshed.contains("stale from an older Crow"))
        #expect(refreshed.contains("crow-workspace"))
    }

    /// `/my-follow-ups` (CROW-1429) ships as a skill named for its slash
    /// command, beside the `/crow-diagnose` its Triage hands items to.
    ///
    /// Under `swift test`, `loadFromRepo` walks up from the test helper, not
    /// from the repo, and there is no bundled template, so this scaffold writes
    /// the **fallback stub**. These assertions are the stub's contract: it still
    /// names the skill and keeps the Corveil read and write rails. The repo copy
    /// is checked by `myFollowUpsRepoSkillIsUnchangedByExpansion` below.
    @Test func myFollowUpsSkillLandsBesideCrowDiagnose() throws {
        let devRoot = try Self.makeTempDevRoot()
        defer { try? FileManager.default.removeItem(atPath: devRoot) }

        LaunchScaffold.run(devRoot: devRoot, configured: true)

        let skills = (devRoot as NSString).appendingPathComponent(".claude/skills")
        let body = try String(
            contentsOfFile: (skills as NSString).appendingPathComponent("my-follow-ups/SKILL.md"),
            encoding: .utf8)
        #expect(body.hasPrefix("---\nname: my-follow-ups\n"))
        #expect(body.contains("--no-capture"))
        #expect(body.contains("ontology_update_entity"))
        #expect(FileManager.default.fileExists(
            atPath: (skills as NSString).appendingPathComponent("crow-diagnose/SKILL.md")))
    }

    /// The repo copy of `/my-follow-ups` is what a dev build and (through its
    /// `Resources/` twin) a release build install. The scaffold runs it through
    /// `CrowAttribution.expandSkillBody`, which must leave it byte-for-byte
    /// alone for every agent: `$ARGUMENTS` is Claude Code's to substitute, and
    /// the text has no attribution placeholders.
    @Test func myFollowUpsRepoSkillIsUnchangedByExpansion() throws {
        var root = URL(fileURLWithPath: #filePath)
        for _ in 0..<5 { root.deleteLastPathComponent() }  // …/Packages/CrowDaemon/Tests/CrowDaemonTests/<file>
        let source = try String(
            contentsOf: root.appendingPathComponent("skills/my-follow-ups/SKILL.md"), encoding: .utf8)

        #expect(source.hasPrefix("---\nname: my-follow-ups\n"))
        #expect(source.contains("Arguments: `$ARGUMENTS`."))
        for kind in [AgentKind.claudeCode, .cursor] {
            #expect(CrowAttribution.expandSkillBody(source, agentKind: kind) == source,
                    "expandSkillBody rewrote the skill for \(kind.rawValue)")
        }
    }

    /// The Manager runs each skill script directly as well as via `bash`
    /// (`settings.json` pre-approves both forms), so each lands executable —
    /// including `cascade.sh`, the `/crow-cascade-epic` helper (CROW-1312),
    /// `triage.sh`, the `/crow-triage` helper (CROW-1325), `queue.sh`, the
    /// `/crow-ci-queue` helper (CROW-1365), `brief.sh`, the
    /// `/crow-backlog-brief` helper (CROW-1367), `release.sh`, the
    /// `/crow-release-review` helper (CROW-1371), `control-room.sh`, the
    /// `/crow-control-room` helper (CROW-1712), `diagnose.sh`, the
    /// `/crow-diagnose` helper (CROW-1415), `release-test.sh` plus its
    /// `mktemp` shim, the `/crow-release-test` helpers (CROW-1724), and
    /// `intake.sh`, the `/my-follow-ups` page helper (#1711).
    @Test func skillScriptsAreExecutable() throws {
        let devRoot = try Self.makeTempDevRoot()
        defer { try? FileManager.default.removeItem(atPath: devRoot) }

        LaunchScaffold.run(devRoot: devRoot, configured: true)

        let claudeDir = (devRoot as NSString).appendingPathComponent(".claude")
        for relative in [
            "skills/crow-workspace/setup.sh",
            "skills/crow-cascade-epic/cascade.sh",
            "skills/crow-triage/triage.sh",
            "skills/crow-ci-queue/queue.sh",
            "skills/crow-backlog-brief/brief.sh",
            "skills/crow-release-review/release.sh",
            "skills/crow-control-room/control-room.sh",
            "skills/crow-diagnose/diagnose.sh",
            "skills/crow-release-test/release-test.sh",
            "skills/crow-release-test/scripts/bin/mktemp",
            "skills/crow-release-test/profiles/corveil-corveil/local_stack.sh",
            "skills/crow-release-test/profiles/corveil-corveil/logs_insights.sh",
            "skills/my-follow-ups/intake.sh",
        ] {
            let path = (claudeDir as NSString).appendingPathComponent(relative)
            #expect(FileManager.default.isExecutableFile(atPath: path), "not executable: \(relative)")
        }
    }

    /// `DaemonOptions.parse` falls back to the current working directory when
    /// nothing is configured. Scaffolding that would scatter `.claude/skills/`
    /// into whatever directory `crowd` was started from, so the unconfigured
    /// case must be a complete no-op.
    @Test func unconfiguredDevRootIsNotScaffolded() throws {
        let devRoot = try Self.makeTempDevRoot()
        defer { try? FileManager.default.removeItem(atPath: devRoot) }

        let warning = LaunchScaffold.run(devRoot: devRoot, configured: false)

        #expect(warning == nil)
        #expect(!FileManager.default.fileExists(
            atPath: (devRoot as NSString).appendingPathComponent(".claude")))
    }

    /// Running on every launch is only safe if it is genuinely idempotent: the
    /// user's `## Known Issues / Corrections` block in `CLAUDE.md` and their
    /// hand-added `settings.local.json` permissions must survive a second pass
    /// (`Scaffolder.mergeSettings`, covered in depth by
    /// `ScaffolderSettingsMergeTests`).
    @Test func rerunPreservesUserCorrectionsAndSettings() throws {
        let devRoot = try Self.makeTempDevRoot()
        defer { try? FileManager.default.removeItem(atPath: devRoot) }
        let claudeDir = (devRoot as NSString).appendingPathComponent(".claude")

        LaunchScaffold.run(devRoot: devRoot, configured: true)

        // Simulate the user editing both files between launches.
        let claudeMDPath = (claudeDir as NSString).appendingPathComponent("CLAUDE.md")
        let base = try String(contentsOfFile: claudeMDPath, encoding: .utf8)
        let marker = "- `crow send` needs a trailing newline to submit."
        try (base + "\n\(marker)\n").write(toFile: claudeMDPath, atomically: true, encoding: .utf8)

        let settingsPath = (claudeDir as NSString).appendingPathComponent("settings.local.json")
        var settings = try String(contentsOfFile: settingsPath, encoding: .utf8)
        settings = settings.replacingOccurrences(
            of: "\"allow\": [", with: "\"allow\": [\n      \"Bash(npm test:*)\",")
        try settings.write(toFile: settingsPath, atomically: true, encoding: .utf8)

        LaunchScaffold.run(devRoot: devRoot, configured: true)

        let claudeMDAfter = try String(contentsOfFile: claudeMDPath, encoding: .utf8)
        #expect(claudeMDAfter.contains("## Known Issues / Corrections"))
        #expect(claudeMDAfter.contains(marker))
        let settingsAfter = try String(contentsOfFile: settingsPath, encoding: .utf8)
        #expect(settingsAfter.contains("Bash(npm test:*)"))
    }
}
