import ArgumentParser
import Foundation
import Testing
import CrowCore
@testable import CrowCLILib

// MARK: - `crow page` command parsing (CROW-1712; `get`, CROW-1716)

private func itemsFile() throws -> URL {
    let file = FileManager.default.temporaryDirectory
        .appendingPathComponent("crow-cli-page-\(UUID().uuidString).json")
    try Data(#"{"contract": "decision-page/1", "items": []}"#.utf8).write(to: file)
    return file
}

@Test func pageGroupRoutesToSubcommands() throws {
    let file = try itemsFile()
    defer { try? FileManager.default.removeItem(at: file) }
    #expect(try Page.parseAsRoot([
        "register", "--surface", "crow-triage", "--url", "https://claude.ai/artifact/x", "--items", file.path,
    ]) is PageRegister)
    #expect(try Page.parseAsRoot(["list"]) is PageList)
    #expect(try Page.parseAsRoot(["list", "--surface", "crow-backlog-brief"]) is PageList)
    #expect(try Page.parseAsRoot(["remove", "--url", "https://claude.ai/artifact/x"]) is PageRemove)
    #expect(try Page.parseAsRoot(["get", "--url", "https://claude.ai/artifact/x"]) is PageGet)
}

@Test func pageRegisterMakesPathsAbsoluteAndTakesTheSessionFromTheEnvironment() throws {
    let file = try itemsFile()
    defer { try? FileManager.default.removeItem(at: file) }
    let cmd = try PageRegister.parse([
        "--surface", "crow-triage", "--url", "https://claude.ai/artifact/x",
        "--items", file.path, "--decisions", ".claude/triage/ci/raw/decisions",
    ])
    let session = UUID().uuidString
    let page = try cmd.registration(environment: ["CROW_SESSION_ID": session], cwd: "/dev")
    #expect(page.items == file.standardizedFileURL.path)
    #expect(page.decisions == "/dev/.claude/triage/ci/raw/decisions")
    #expect(page.session == session)

    // An explicit --session wins; a junk environment value is ignored.
    let explicit = try PageRegister.parse([
        "--surface", "crow-triage", "--url", "https://claude.ai/artifact/x", "--session", session,
    ])
    #expect(try explicit.registration(environment: ["CROW_SESSION_ID": UUID().uuidString], cwd: "/").session == session)
    #expect(try explicit.registration(environment: [:], cwd: "/").items == nil)
    let bare = try PageRegister.parse(["--surface", "crow-triage", "--url", "https://claude.ai/artifact/x"])
    #expect(try bare.registration(environment: ["CROW_SESSION_ID": "manager"], cwd: "/").session == nil)
}

@Test func absolutePathResolvesRelativeHomeAndDotDot() {
    #expect(absolutePath("a/../b/items.json", cwd: "/dev") == "/dev/b/items.json")
    #expect(absolutePath("/x/./y", cwd: "/dev") == "/x/y")
    #expect(absolutePath("~/p", cwd: "/dev").hasPrefix("/"))
}

@Test(arguments: [
    ["--surface", "crow-triage", "--url", "claude.ai/artifact/x"],                    // not http(s)
    ["--surface", "Crow Triage", "--url", "https://claude.ai/artifact/x"],            // bad surface
    ["--surface", "crow-triage", "--url", "https://claude.ai/artifact/x", "--session", "manager-2"],
    ["--surface", "crow-triage", "--url", "https://claude.ai/artifact/x", "--items", "/no/such/items.json"],
    ["--surface", "crow-triage", "--url", "https://claude.ai/artifact/x", "--title", "  "],
    ["--url", "https://claude.ai/artifact/x"],                                        // no --surface
    ["--surface", "crow-triage"],                                                     // no --url
])
func pageRegisterRejects(_ args: [String]) {
    #expect(throws: (any Error).self) { try PageRegister.parse(args) }
}

@Test func pageListAndRemoveRejectBadValues() {
    #expect(throws: (any Error).self) { try PageList.parse(["--surface", "Bad Surface"]) }
    #expect(throws: (any Error).self) { try PageList.parse(["--session", "nope"]) }
    #expect(throws: (any Error).self) { try PageRemove.parse(["--url", "not a url"]) }
    #expect(throws: (any Error).self) { try PageRemove.parse([]) }
    #expect(throws: (any Error).self) { try PageGet.parse(["--url", "not a url"]) }
    #expect(throws: (any Error).self) { try PageGet.parse([]) }
}
