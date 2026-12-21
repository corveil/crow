import ArgumentParser
import CrowIPC
import Foundation
import Testing
@testable import CrowCLILib

// MARK: - `crow group` command parsing (crow#1826)

@Test func groupRoutesToSubcommands() throws {
    let id = UUID().uuidString
    #expect(try GroupCommand.parseAsRoot(["list"]) is GroupList)
    #expect(try GroupCommand.parseAsRoot(["create", "--name", "Release"]) is GroupCreate)
    #expect(try GroupCommand.parseAsRoot(["rename", "--group", id, "Release 2"]) is GroupRename)
    #expect(try GroupCommand.parseAsRoot(["delete", "--group", id]) is GroupDelete)
    #expect(try GroupCommand.parseAsRoot(["add", "--group", id, "--session", id]) is GroupAdd)
    #expect(try GroupCommand.parseAsRoot(["remove", "--session", id]) is GroupRemove)
}

@Test func groupVerbsSendTheirParams() throws {
    let group = UUID().uuidString
    let a = UUID().uuidString
    let b = UUID().uuidString
    #expect(try GroupCreate.parse(["--name", "Release"]).params() == ["name": .string("Release")])
    #expect(try GroupRename.parse(["--group", group, "Release 2"]).params()
        == ["group_id": .string(group), "name": .string("Release 2")])
    #expect(try GroupDelete.parse(["--group", group]).params() == ["group_id": .string(group)])
    // Both spellings of several sessions.
    let together = try GroupAdd.parse(["--group", group, "--session", a, b]).params()
    let repeated = try GroupAdd.parse(["--group", group, "--session", a, "--session", b]).params()
    #expect(together == ["group_id": .string(group), "session_ids": .array([.string(a), .string(b)])])
    #expect(repeated == together)
    #expect(try GroupRemove.parse(["--session", a, b]).params()
        == ["session_ids": .array([.string(a), .string(b)])])
}

@Test(arguments: [
    ["add", "--group", "not-a-uuid", "--session", "6B1C1F6E-1C2B-4E54-9C61-0D7A0E4F1A11"],
    ["add", "--group", "6B1C1F6E-1C2B-4E54-9C61-0D7A0E4F1A11"],
    ["add", "--group", "6B1C1F6E-1C2B-4E54-9C61-0D7A0E4F1A11", "--session", "manager-2"],
    ["remove"],
    ["remove", "--session", "manager-2"],
    ["rename", "--group", "x", "name"],
    ["rename", "--group", "6B1C1F6E-1C2B-4E54-9C61-0D7A0E4F1A11"],
    ["delete"],
    ["create"],
])
func groupRefusesBadArguments(args: [String]) {
    #expect(throws: (any Error).self) { try GroupCommand.parseAsRoot(args) }
}
