import Foundation
import Testing
@testable import CrowCLILib

@Test func webhookVerbsParse() throws {
    let id = UUID().uuidString
    #expect(try WebhookCommand.parseAsRoot(["list", "--session", id]) is WebhookList)
    #expect(try WebhookSet.parse(["bot", "--header", "Authorization", "--header", "X-A"]).header == ["Authorization", "X-A"])
    #expect(try WebhookRoute.parse(["bot", "--default"]).default)
    #expect(try WebhookRoute.parse(["off", "--repo", "a/b"]).repo == "a/b")
    #expect(try WebhookTest.parse(["bot"]).name == "bot")
    #expect(try WebhookRemove.parse(["bot"]).name == "bot")
}

@Test func webhookVerbsRejectBadInput() {
    for args in [["off"], ["a b"], ["bot", "--format", "xml"], ["bot", "--stdin", "--header", "A"]] {
        #expect(throws: (any Error).self, "\(args)") { _ = try WebhookSet.parse(args) }
    }
    for args in [["bot"], ["bot", "--default", "--repo", "a/b"], ["bot", "--session", "x"]] {
        #expect(throws: (any Error).self, "\(args)") { _ = try WebhookRoute.parse(args) }
    }
    // A secret on the command line would be in the shell's history.
    #expect(throws: (any Error).self) { _ = try WebhookSet.parse(["bot", "--url", "https://x"]) }
}

@Test func webhookStdinIsAnAddressThenHeaders() throws {
    let input = try WebhookInput(lines: ["https://x.example/h\r", "", "Authorization: Bearer a:b"])
    #expect(input == WebhookInput(url: "https://x.example/h", headers: ["Authorization": "Bearer a:b"]))
    #expect(throws: (any Error).self) { _ = try WebhookInput(lines: []) }
    #expect(throws: (any Error).self) { _ = try WebhookInput(lines: ["https://x", "nocolon"]) }
}
