import ArgumentParser
import CrowCore
import CrowIPC
import Foundation
import Testing
@testable import CrowCLILib

// MARK: - `crow flag` command parsing (crow#1810)

@Test func flagGroupRoutesToSubcommands() throws {
    #expect(try TrialFlag.parseAsRoot(["list"]) is FlagList)
    #expect(try TrialFlag.parseAsRoot(["on", "threads.idlePark"]) is FlagOn)
    #expect(try TrialFlag.parseAsRoot(["off", "threads.idlePark"]) is FlagOff)
    #expect(try TrialFlag.parseAsRoot(["clear", "threads.idlePark", "--session", UUID().uuidString]) is FlagClear)
    #expect(try TrialFlag.parseAsRoot(["verdict", "threads.idlePark", "kill"]) is FlagVerdict)
}

@Test func flagOnSendsTheKeyTheDaysAndTheSession() throws {
    #expect(try FlagOn.parse(["a.b"]).params() == ["key": .string("a.b"), "enabled": .bool(true)])
    #expect(try FlagOn.parse(["a.b", "--days", "1"]).params()
        == ["key": .string("a.b"), "enabled": .bool(true), "days": .int(1)])
    let session = UUID().uuidString
    #expect(try FlagOn.parse(["a.b", "--session", session]).params()
        == ["key": .string("a.b"), "enabled": .bool(true), "session_id": .string(session)])
    #expect(try FlagOff.parse(["a.b", "--session", session]).params()
        == ["key": .string("a.b"), "enabled": .bool(false), "session_id": .string(session)])
    #expect(try FlagClear.parse(["a.b", "--session", session]).params()
        == ["key": .string("a.b"), "clear": .bool(true), "session_id": .string(session)])
}

@Test(arguments: [
    ["a.b", "--days", "0"],
    ["a.b", "--days", "31"],
    ["a.b", "--days", "-1"],
    ["a.b", "--session", "manager-2"],
    ["a.b", "--days", "3", "--session", "6B1C1F6E-1C2B-4E54-9C61-0D7A0E4F1A11"],
])
func flagOnRefusesBadArguments(args: [String]) {
    #expect(throws: (any Error).self) { try FlagOn.parse(args) }
}

@Test func flagClearNeedsASession() {
    #expect(throws: (any Error).self) { try FlagClear.parse(["a.b"]) }
}

@Test func flagVerdictTakesKeepOrKillAndANote() throws {
    let kill = try FlagVerdict.parse(["a.b", "kill", "--note", "no movement", "--by", "Ada"])
    #expect(kill.params() == [
        "key": .string("a.b"), "verdict": .string("kill"), "note": .string("no movement"), "by": .string("Ada"),
    ])
    #expect(try FlagVerdict.parse(["a.b", "keep"]).params() == ["key": .string("a.b"), "verdict": .string("keep")])
    #expect(throws: (any Error).self) { try FlagVerdict.parse(["a.b", "maybe"]) }
    #expect(throws: (any Error).self) { try FlagVerdict.parse(["a.b"]) }
}
