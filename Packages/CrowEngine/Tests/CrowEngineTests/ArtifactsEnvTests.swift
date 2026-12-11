import Foundation
import Testing
import CrowCore
@testable import CrowEngine

/// The whole artifact loop only works if the path an agent is told to WRITE to
/// (the injected env) is the same path the daemon SERVES from. Both derive from
/// `CrowCore.ArtifactPaths`, so pin that they agree, and that the scaffolded
/// skill points at the same env var (CROW-593).
@Suite struct ArtifactsEnvTests {
    @Test func injectedEnvMatchesArtifactPaths() {
        let id = UUID()
        let env = SessionService.artifactsEnv(sessionID: id)
        #expect(env["CROW_SESSION_ID"] == id.uuidString)
        #expect(env["CROW_ARTIFACTS_DIR"] == ArtifactPaths.dir(sessionID: id).path)
    }

    /// #1709: a shared job's fresh Manager has a state directory in its own
    /// folder, and every terminal of that session (a rebuilt pane too) is
    /// told where it is. Other sessions have none and get no variable.
    @Test func aSessionWithAJobStateDirectoryIsToldWhereItIs() throws {
        let devRoot = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("crow-1709-env-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: devRoot) }
        let id = UUID()
        #expect(SessionSurfaceController.artifactsEnv(sessionID: id, devRoot: devRoot.path)["CROW_JOB_STATE_DIR"] == nil)

        let dir = JobStatePaths.dir(sessionID: id, devRoot: devRoot.path)
        try JobStateFiles.write([:], to: dir)
        let env = SessionSurfaceController.artifactsEnv(sessionID: id, devRoot: devRoot.path)
        #expect(env["CROW_JOB_STATE_DIR"] == dir.path)
        #expect(env["CROW_SESSION_ID"] == id.uuidString)
        #expect(SessionSurfaceController.artifactsEnv(sessionID: UUID(), devRoot: devRoot.path)["CROW_JOB_STATE_DIR"] == nil)
        // No dev root configured, no variable.
        #expect(SessionSurfaceController.artifactsEnv(sessionID: id)["CROW_JOB_STATE_DIR"] == nil)
        // The SDK runtime's child gets the same.
        let sdk = AgentRuntimeEnvironment.build(
            sessionID: id, base: [:], telemetryPort: nil, gateway: nil, devRoot: devRoot.path, readFile: { _ in nil })
        #expect(sdk["CROW_JOB_STATE_DIR"] == dir.path)
    }

    /// The state directory is in the Manager's working directory
    /// (`ManagerIdentity`), where a sandboxed agent can write.
    @Test func theJobStateDirectoryIsInTheManagersWorkingDirectory() {
        let id = UUID()
        let devRoot = "/dev/root"
        #expect(JobStatePaths.dir(sessionID: id, devRoot: devRoot).deletingLastPathComponent().path
            == ManagerIdentity.directory(devRoot: devRoot, sessionID: id))
        #expect(ManagerIdentity.resolvedCwd(requested: devRoot, sessionID: id, isPrimary: false, devRoot: devRoot)
            == ManagerIdentity.directory(devRoot: devRoot, sessionID: id))
    }

    @Test func showImageSkillIsBundledAndReferencesTheEnv() {
        let body = Scaffolder.bundledShowImageSkill()
        #expect(body.contains("name: crow-show-image"))
        #expect(body.contains("CROW_ARTIFACTS_DIR"))
    }

    /// #1592: agents learn that a rendered video goes in the same dir, from the
    /// scaffolded skill and its inline fallback alike.
    @Test func showImageSkillTellsAgentsAboutVideos() {
        for body in [Scaffolder.bundledShowImageSkill(), Scaffolder.showImageSkillBody] {
            #expect(body.contains("MP4, WEBM, MOV"))
            #expect(body.contains("Artifacts panel"))
            #expect(!body.contains("Images panel"))
            // The copy keeps the source extension: the extension decides image
            // vs video, so a hard-coded `.png` would turn a film into a broken
            // image (review Yellow on #1593).
            #expect(body.contains(#"cp <file> "$CROW_ARTIFACTS_DIR/<name>.<ext>""#))
            #expect(!body.contains(#"/<name>.png""#))
            #expect(body.contains("Keep the file's own extension"))
        }
    }

    @Test func imageSlashCommandIsBundled() {
        let body = Scaffolder.bundledImageCommand()
        #expect(body.contains("$ARGUMENTS"))
        #expect(body.contains("CROW_ARTIFACTS_DIR"))
        #expect(body.contains("image or video"))
        #expect(body.contains("own extension"))
    }
}
