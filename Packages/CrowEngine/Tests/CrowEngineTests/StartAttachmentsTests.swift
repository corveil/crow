import CrowCore
import CrowIPC
import Foundation
import Testing
@testable import CrowEngine

/// Files attached in New, before their session exists.
@Suite("Start attachments")
struct StartAttachmentsTests {
    private struct Fixture {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("start-attachments-\(UUID().uuidString)")
        let draft = UUID()
        func folder(_ id: UUID) -> URL { root.appendingPathComponent(id.uuidString) }
        func upload(_ name: String, _ text: String = "x") throws {
            try FileManager.default.createDirectory(at: folder(draft), withIntermediateDirectories: true)
            try Data(text.utf8).write(to: folder(draft).appendingPathComponent(name))
        }
        func remove() { try? FileManager.default.removeItem(at: root) }
    }

    private func param(_ draft: String, _ names: [JSONValue]) -> [String: JSONValue] {
        ["attachments": .object(["draft": .string(draft), "names": .array(names)])]
    }

    @Test func readsTheParam() throws {
        let id = UUID()
        #expect(try StartAttachments.from(params: [:]) == nil)
        #expect(try StartAttachments.from(params: ["attachments": .null]) == nil)
        #expect(try StartAttachments.from(params: param(id.uuidString, [])) == nil)
        #expect(try StartAttachments.from(params: param(id.uuidString, [.string("a.png")]))
            == StartAttachments(draft: id, names: ["a.png"]))
        for bad: [String: JSONValue] in [
            ["attachments": .array([.string("a.png")])], param("../etc", [.string("a.png")]),
            param(id.uuidString, [.int(1)]), param(id.uuidString, [.string("")]),
            param(id.uuidString, Array(repeating: .string("a.png"), count: StartAttachments.maxFiles + 1)),
        ] {
            #expect(throws: StartAttachments.Invalid.self, "\(bad)") { try StartAttachments.from(params: bad) }
        }
    }

    @Test func refusesAFileThatIsGoneOrOutsideTheDraft() throws {
        let f = Fixture()
        defer { f.remove() }
        try f.upload("a.png")
        for name in ["gone.png", "../a.png", ".hidden"] {
            #expect(throws: StartAttachments.Invalid.self) {
                try StartAttachments(draft: f.draft, names: ["a.png", name]).uploaded(folder: f.folder)
            }
        }
    }

    @Test func copiesTheFilesAndKeepsTheUploads() throws {
        let f = Fixture()
        defer { f.remove() }
        try f.upload("a.png", "picture")
        let files = try StartAttachments(draft: f.draft, names: ["a.png"]).uploaded(folder: f.folder)
        let session = UUID()
        let own = StartAttachments.adopt(files, into: session, folder: f.folder)
        #expect(own.map(\.name) == ["a.png"])
        #expect(own.first?.path == f.folder(session).appendingPathComponent("a.png").path)
        #expect(try String(contentsOfFile: own[0].path, encoding: .utf8) == "picture")
        #expect(FileManager.default.fileExists(atPath: files[0].path), "a start put back still has its files")
    }

    @Test func aFileThatCantBeCopiedIsHandedOverWhereItIs() throws {
        let f = Fixture()
        defer { f.remove() }
        try f.upload("a.png")
        let files = try StartAttachments(draft: f.draft, names: ["a.png"]).uploaded(folder: f.folder)
        let session = UUID()
        // A file where the session's folder should be.
        try Data().write(to: f.folder(session))
        #expect(StartAttachments.adopt(files, into: session, folder: f.folder) == files)
    }

    @Test func aManagersPromptListsTheFiles() {
        let files = [AgentRuntimeAttachment(path: "/t/a.png", name: "a.png")]
        #expect(StartAttachments.prompt("Look at this", listing: files)
            == "Look at this\n\nAttached files:\n- /t/a.png")
        #expect(StartAttachments.prompt(nil, listing: files) == "Attached files:\n- /t/a.png")
        #expect(StartAttachments.prompt("Look", listing: []) == "Look")
        #expect(StartAttachments.prompt(nil, listing: []) == nil)
    }
}
