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

    /// #1709: a shared job's fresh Manager has a state directory, and every
    /// terminal of that session (a rebuilt pane too) is told where it is.
    /// Other sessions have none and get no variable.
    @Test func aSessionWithAJobStateDirectoryIsToldWhereItIs() throws {
        let root = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("crow-1709-env-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let id = UUID()
        #expect(SessionSurfaceController.artifactsEnv(sessionID: id, jobStateRoot: root)["CROW_JOB_STATE_DIR"] == nil)

        let dir = JobStatePaths.dir(sessionID: id, root: root)
        try JobStateFiles.write([:], to: dir)
        let env = SessionSurfaceController.artifactsEnv(sessionID: id, jobStateRoot: root)
        #expect(env["CROW_JOB_STATE_DIR"] == dir.path)
        #expect(env["CROW_SESSION_ID"] == id.uuidString)
        #expect(SessionSurfaceController.artifactsEnv(sessionID: UUID(), jobStateRoot: root)["CROW_JOB_STATE_DIR"] == nil)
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
