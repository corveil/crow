import ArgumentParser
import CrowIPC
import Foundation
import Testing
@testable import CrowCLILib

// MARK: - `crow machine` command parsing (crow#1821)

@Test func machineGroupRoutesToSubcommands() throws {
    #expect(try Machine.parseAsRoot(["show"]) is MachineShow)
    #expect(try Machine.parseAsRoot(["label", "Mac mini"]) is MachineLabel)
    #expect(try Machine.parseAsRoot(["label", "--clear"]) is MachineLabel)
}

@Test func machineLabelSendsTheNameOrNullToClear() throws {
    #expect(try MachineLabel.parse(["Mac mini (reviews)"]).params() == ["label": .string("Mac mini (reviews)")])
    #expect(try MachineLabel.parse(["--clear"]).params() == ["label": .null])
    // An empty name is sent as-is; crowd reads it as "back to the host name".
    #expect(try MachineLabel.parse([""]).params() == ["label": .string("")])
}

@Test(arguments: [
    [String](),
    ["Mac mini", "--clear"],
])
func machineLabelRefusesBadArguments(args: [String]) {
    #expect(throws: (any Error).self) { try MachineLabel.parse(args) }
}
