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

    /// An image the agent only opened is the runner's copy for the SDK view: it
    /// stays out of the list, and still serves.
    @Test @MainActor func imagesTheAgentOnlyOpenedArentListed() async throws {
        let sessionID = UUID().uuidString
        let dir = try #require(Artifacts.dir(sessionID: sessionID))
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let viewed = "viewed-" + String(repeating: "0a", count: 16) + ".png"
        for name in ["shot.png", "viewed-site.png", viewed] {
            try Data([0x00]).write(to: dir.appendingPathComponent(name))
        }
        #expect(Set(Artifacts.list(sessionID: sessionID).map(\.name)) == ["shot.png", "viewed-site.png"])
        #expect(Artifacts.isViewedImage(viewed))
        #expect(Artifacts.isSafeMediaName(viewed))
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
        #expect(images.first?.objectValue?["version"] == nil)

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

    /// #1772: each file carries a `version` from its size and millisecond
    /// mtime. `mtime` is whole seconds, so a rewrite of the same name and size
    /// within one second looks unchanged there, and the web UI would keep
    /// showing the old image; `version` still moves. It matches the image's
    /// ETag token.
    @Test @MainActor func filesCarryAVersionThatTellsQuickRewritesApart() async throws {
        let sessionID = UUID().uuidString
        let dir = try #require(Artifacts.dir(sessionID: sessionID))
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let file = dir.appendingPathComponent("shot.png")
        try Data("aaa".utf8).write(to: file)
        let second = Date(timeIntervalSince1970: 1_700_000_000)
        try FileManager.default.setAttributes(
            [.modificationDate: second.addingTimeInterval(0.1)], ofItemAtPath: file.path)

        func entry() async throws -> [String: JSONValue] {
            let resp = await Self.router().handle(
                request: JSONRPCRequest(id: 1, method: "list-artifacts",
                                        params: ["session_id": .string(sessionID)]))
            let files = resp.result?["files"]?.arrayValue?.compactMap(\.objectValue) ?? []
            return try #require(files.first { $0["name"]?.stringValue == "shot.png" })
        }
        let first = try await entry()
        let v1 = try #require(first["version"]?.stringValue)
        #expect("\"\(v1)\"" == Artifacts.entityTag(size: 3, mtime: second.addingTimeInterval(0.1)))

        // Same name, same size, same whole second: only `version` moves.
        try Data("bbb".utf8).write(to: file)
        try FileManager.default.setAttributes(
            [.modificationDate: second.addingTimeInterval(0.9)], ofItemAtPath: file.path)
        let rewritten = try await entry()
        #expect(rewritten["mtime"] == first["mtime"])
        #expect(rewritten["size"] == first["size"])
        #expect(rewritten["version"]?.stringValue != v1)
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

    // MARK: - Decision pages (#1715)

    /// A dev root of its own, never the user's (ADR 0012).
    private static func tempDevRoot() throws -> String {
        let dir = (NSTemporaryDirectory() as NSString)
            .appendingPathComponent("crowd-artifact-pages-\(UUID().uuidString)")
        try FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
        return dir
    }

    private static func write(_ text: String, to path: String) throws {
        try FileManager.default.createDirectory(
            atPath: (path as NSString).deletingLastPathComponent, withIntermediateDirectories: true)
        try Data(text.utf8).write(to: URL(fileURLWithPath: path))
    }

    @MainActor
    private static func listArtifacts(
        _ sessionID: String, devRoot: String, appState: AppState = AppState()
    ) async -> JSONRPCResponse {
        await makeCommandRouter(
            appState: appState, store: JSONStore.temporary(), git: GitManager(),
            devRoot: devRoot, cockpit: nil)
            .handle(request: JSONRPCRequest(id: 1, method: "list-artifacts",
                                            params: ["session_id": .string(sessionID)]))
    }

    private static let briefItems = """
        {"contract": "decision-page/1", "surface": "crow-backlog-brief", "title": "Backlog Brief",
         "run_id": "r20261211", "run_at": "2026-12-11T09:00:00Z", "page_url": "https://claude.ai/artifact/Br1ef",
         "items": [
           {"id": "acme-api-51", "title": "Merge #51", "choices": [{"value": "go", "label": "Merge"}]},
           {"id": "acme-web-9", "title": "Close the banner", "choices": [{"value": "drop", "label": "Close"}]},
           {"id": "acme-web-12", "title": "Retry the flake", "choices": [{"value": "go", "label": "Retry"}]}
         ]}
        """

    /// The session's registered pages come back as `pages`, each with
    /// `kind: "page"` and `page-list`'s fields, newest run first. Another
    /// session's page isn't listed, and no page leaks into `files` or `images`.
    @Test @MainActor func sessionWithPagesListsThem() async throws {
        let devRoot = try Self.tempDevRoot()
        defer { try? FileManager.default.removeItem(atPath: devRoot) }
        let manager = Session(name: "backlog brief", kind: .manager)
        let other = UUID()
        let appState = AppState()
        appState.sessions.append(manager)

        // The brief: three cards, one decided in the last read-back.
        let folder = "\(devRoot)/.claude/backlog-brief/acme"
        try Self.write(Self.briefItems, to: "\(folder)/published/items.json")
        try Self.write(#"{"status": "go", "note": "", "by": "u_1", "at": "2026-12-11T10:00:00Z"}"#,
                       to: "\(folder)/raw/decisions/acme-api-51.json")

        let registry = PageRegistry(devRoot: devRoot)
        let day = Date(timeIntervalSince1970: 1_797_000_000)
        try registry.register(PageRegistration(
            url: "https://claude.ai/artifact/Br1ef", surface: "crow-backlog-brief",
            items: "\(folder)/published/items.json", decisions: "\(folder)/raw/decisions",
            session: manager.id.uuidString), now: day)
        // A page with no items.json, registered later: listed first, no counts.
        try registry.register(PageRegistration(
            url: "https://claude.ai/artifact/Fl4g", surface: "flag-audit",
            session: manager.id.uuidString, title: "Flag audit"), now: day.addingTimeInterval(60))
        try registry.register(PageRegistration(
            url: "https://claude.ai/artifact/0ther", surface: "crow-triage",
            session: other.uuidString, title: "Someone else's"), now: day.addingTimeInterval(120))

        // The session's own scratch dir holds a screenshot too.
        let dir = try #require(Artifacts.dir(sessionID: manager.id.uuidString))
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        try Data([0x00]).write(to: dir.appendingPathComponent("shot.png"))

        // The web client sends the id as Crow stores it; a lowercase id matches too.
        for sessionID in [manager.id.uuidString, manager.id.uuidString.lowercased()] {
            let resp = await Self.listArtifacts(sessionID, devRoot: devRoot, appState: appState)
            #expect(resp.error == nil)
            let pages = resp.result?["pages"]?.arrayValue?.compactMap(\.objectValue) ?? []
            #expect(pages.map { $0["url"]?.stringValue } == [
                "https://claude.ai/artifact/Fl4g", "https://claude.ai/artifact/Br1ef",
            ], "this session's pages only, newest run first")
            #expect(pages.allSatisfy { $0["kind"] == .string("page") })

            let flag = try #require(pages.first)
            #expect(flag["title"] == .string("Flag audit"))
            #expect(flag["waiting"] == .null, "no items.json: no count")

            let brief = try #require(pages.last)
            #expect(brief["title"] == .string("Backlog Brief"), "the title comes from items.json")
            #expect(brief["surface"] == .string("crow-backlog-brief"))
            #expect(brief["item_count"] == .int(3))
            #expect(brief["waiting"] == .int(2))
            #expect(brief["waiting_ids"] == .array([.string("acme-web-9"), .string("acme-web-12")]))
            #expect(brief["session_name"] == .string("backlog brief"))

            // The files are untouched, and no page is one of them.
            let files = resp.result?["files"]?.arrayValue?.compactMap(\.objectValue) ?? []
            #expect(files.map { $0["name"]?.stringValue } == ["shot.png"])
            #expect(resp.result?["images"]?.arrayValue?.count == 1)
        }

        // Each page reads the same as `page-list --session`.
        let listed = await makeCommandRouter(
            appState: appState, store: JSONStore.temporary(), git: GitManager(),
            devRoot: devRoot, cockpit: nil)
            .handle(request: JSONRPCRequest(id: 2, method: "page-list",
                                            params: ["session": .string(manager.id.uuidString)]))
        let strip = await Self.listArtifacts(manager.id.uuidString, devRoot: devRoot, appState: appState)
        let stripPages = (strip.result?["pages"]?.arrayValue ?? []).compactMap { page -> JSONValue? in
            guard var object = page.objectValue else { return nil }
            object["kind"] = nil
            return .object(object)
        }
        #expect(stripPages == listed.result?["pages"]?.arrayValue)
    }

    /// A session that registered no page gets an empty `pages`, whether the
    /// registry holds other sessions' pages or doesn't exist yet.
    @Test @MainActor func sessionWithoutPagesListsNone() async throws {
        let devRoot = try Self.tempDevRoot()
        defer { try? FileManager.default.removeItem(atPath: devRoot) }
        let sessionID = UUID().uuidString

        let none = await Self.listArtifacts(sessionID, devRoot: devRoot)
        #expect(none.error == nil)
        #expect(none.result?["pages"] == .array([]), "no pages.json yet")

        try PageRegistry(devRoot: devRoot).register(PageRegistration(
            url: "https://claude.ai/artifact/0ther", surface: "crow-triage",
            session: UUID().uuidString, title: "Someone else's"))
        let others = await Self.listArtifacts(sessionID, devRoot: devRoot)
        #expect(others.error == nil)
        #expect(others.result?["pages"] == .array([]), "only other sessions' pages")

        // A non-UUID keeps its old answer, with an empty `pages`.
        let bad = await Self.listArtifacts("not-a-uuid", devRoot: devRoot)
        #expect(bad.error == nil)
        #expect(bad.result?["pages"] == .array([]))
    }

    /// A pages.json that isn't a registry lists no pages and doesn't fail the
    /// call, so the strip still shows the session's files.
    @Test @MainActor func unreadableRegistryStillListsFiles() async throws {
        let devRoot = try Self.tempDevRoot()
        defer { try? FileManager.default.removeItem(atPath: devRoot) }
        try Self.write("not json", to: PageRegistry.path(devRoot: devRoot))
        let sessionID = UUID().uuidString
        let dir = try #require(Artifacts.dir(sessionID: sessionID))
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        try Data([0x00]).write(to: dir.appendingPathComponent("shot.png"))

        let resp = await Self.listArtifacts(sessionID, devRoot: devRoot)
        #expect(resp.error == nil)
        #expect(resp.result?["pages"] == .array([]))
        #expect(resp.result?["files"]?.arrayValue?.count == 1)
    }
}
