import Foundation
import Testing
import CrowCore
import CrowEngine
import CrowGit
import CrowIPC
import CrowPersistence
@testable import CrowDaemon

/// #819: the `list-artifacts` handler behind the `crow list-artifacts` verb —
/// it returns each image's absolute on-disk `path` plus the session's `dir` so
/// an agent that wrote via `$CROW_ARTIFACTS_DIR` can verify what landed.
@Suite("Artifacts handler")
struct ArtifactsHandlerTests {

    @MainActor
    private static func router() -> CommandRouter {
        makeCommandRouter(
            appState: AppState(), store: JSONStore.temporary(), git: GitManager(),
            devRoot: NSTemporaryDirectory(), cockpit: nil)
    }

    // MARK: - list-artifacts

    @Test @MainActor func includesOnDiskPathAndDir() async throws {
        let sessionID = UUID().uuidString
        let dir = try #require(Artifacts.dir(sessionID: sessionID))
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        try Data([0x00]).write(to: dir.appendingPathComponent("shot.png"))

        let resp = await Self.router().handle(
            request: JSONRPCRequest(id: 1, method: "list-artifacts",
                                    params: ["session_id": .string(sessionID)]))

        #expect(resp.error == nil)
        #expect(resp.result?["dir"]?.stringValue == dir.path)
        let image = try #require(resp.result?["images"]?.arrayValue?.first?.objectValue)
        #expect(image["name"]?.stringValue == "shot.png")
        #expect(image["path"]?.stringValue == dir.appendingPathComponent("shot.png").path)
        // The web caller's existing keys are untouched.
        #expect(image["url"]?.stringValue == "/artifacts/\(sessionID)/shot.png")
    }

    /// #1592: `files` lists images and videos with their kind; `images` keeps
    /// its old contents (images only) so an older client never meets a video.
    @Test @MainActor func filesCarryKindsAndImagesStayImagesOnly() async throws {
        let sessionID = UUID().uuidString
        let dir = try #require(Artifacts.dir(sessionID: sessionID))
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        try Data([0x00]).write(to: dir.appendingPathComponent("shot.png"))
        try Data([0x00, 0x01]).write(to: dir.appendingPathComponent("clip.mp4"))
        try Data([0x00]).write(to: dir.appendingPathComponent("notes.txt"))

        let resp = await Self.router().handle(
            request: JSONRPCRequest(id: 1, method: "list-artifacts",
                                    params: ["session_id": .string(sessionID)]))
        #expect(resp.error == nil)

        let images = resp.result?["images"]?.arrayValue ?? []
        #expect(images.compactMap { $0.objectValue?["name"]?.stringValue } == ["shot.png"])
        // The old entries gain no new key.
        #expect(images.first?.objectValue?["kind"] == nil)

        let files = resp.result?["files"]?.arrayValue?.compactMap(\.objectValue) ?? []
        var kinds: [String: String] = [:]
        for file in files {
            if let name = file["name"]?.stringValue { kinds[name] = file["kind"]?.stringValue }
        }
        #expect(kinds == ["shot.png": "image", "clip.mp4": "video"])
        let clip = try #require(files.first { $0["name"]?.stringValue == "clip.mp4" })
        #expect(clip["size"] == .int(2))
        #expect(clip["url"]?.stringValue == "/artifacts/\(sessionID)/clip.mp4")
        #expect(clip["path"]?.stringValue == dir.appendingPathComponent("clip.mp4").path)
    }

    /// A non-UUID keeps the pre-#819 shape (empty list, no error) so the web
    /// caller is unaffected; `dir`/`path` are simply absent.
    @Test @MainActor func omitsDirForNonUUIDSession() async {
        let resp = await Self.router().handle(
            request: JSONRPCRequest(id: 1, method: "list-artifacts",
                                    params: ["session_id": .string("not-a-uuid")]))
        #expect(resp.error == nil)
        #expect(resp.result?["images"] == .array([]))
        #expect(resp.result?["dir"] == nil)
    }

    @Test @MainActor func requiresSessionID() async {
        let resp = await Self.router()
            .handle(request: JSONRPCRequest(id: 1, method: "list-artifacts"))
        #expect(resp.error?.code == RPCErrorCode.invalidParams)
    }
}
