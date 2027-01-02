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

// MARK: - `crow machine fleet-preview` (crow#1825)

@Test func machineFleetPreviewSendsOnlyTheFiltersGiven() throws {
    #expect(try Machine.parseAsRoot(["fleet-preview"]) is MachineFleetPreview)
    #expect(try MachineFleetPreview.parse([]).params() == [:])
    #expect(try MachineFleetPreview.parse(["--destination", "https://corveil.example"]).params()
        == ["destination": .string("https://corveil.example")])
    #expect(try MachineFleetPreview.parse(["--workspace", "RadiusMethod", "--destination", "https://c.example/"]).params()
        == ["destination": .string("https://c.example/"), "workspace": .string("RadiusMethod")])
}

// MARK: - `crow machine doctor`

@Test func machineDoctorSendsTheWorkspaceAndListsOnlyProblems() throws {
    #expect(try Machine.parseAsRoot(["doctor"]) is MachineDoctor)
    #expect(try MachineDoctor.parse([]).params() == [:])
    #expect(try MachineDoctor.parse(["--workspace", "Acme"]).params() == ["workspace": .string("Acme")])
    let result: [String: JSONValue] = ["ok": .bool(false), "checks": .array([
        .object(["check": .string("build"), "status": .string("ok"), "subject": .null, "text": .string("fine"), "fix": .null]),
        .object(["check": .string("clone"), "status": .string("warn"), "subject": .string("Acme: acme/api"),
                 "text": .string("it isn't cloned"), "fix": .string("gh repo clone acme/api")]),
        .object(["check": .string("heartbeat"), "status": .string("fail"), "subject": .null,
                 "text": .string("off"), "fix": .null]),
    ])]
    #expect(MachineDoctor.problemLines(result) == [
        "WARN clone: Acme: acme/api: it isn't cloned", "     fix: gh repo clone acme/api", "FAIL heartbeat: off",
    ])
}

// crow#1832: `crow machine set --always-on`.

@Test func machineSetSendsAlwaysOnOrNullForTheBatteryRule() throws {
    #expect(try Machine.parseAsRoot(["set", "--always-on", "true"]) is MachineSet)
    #expect(try MachineSet.parse(["--always-on", "true"]).params() == ["always_on": .bool(true)])
    #expect(try MachineSet.parse(["--always-on", "FALSE"]).params() == ["always_on": .bool(false)])
    #expect(try MachineSet.parse(["--always-on", "auto"]).params() == ["always_on": .null])
    #expect(throws: (any Error).self) { try MachineSet.parse(["--always-on", "yes"]) }
    #expect(throws: (any Error).self) { try MachineSet.parse([]) }
}
