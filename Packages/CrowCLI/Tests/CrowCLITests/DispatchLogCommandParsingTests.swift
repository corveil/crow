import ArgumentParser
import CrowIPC
import Foundation
import Testing
@testable import CrowCLILib

/// `crow dispatch-log` (crow#1805).
@Test func dispatchLogSendsNoLimitByDefault() throws {
    let cmd = try DispatchLogCommand.parse([])
    try cmd.validate()
    #expect(cmd.sentParams().isEmpty)
}

@Test func dispatchLogSendsItsLimit() throws {
    let cmd = try DispatchLogCommand.parse(["--limit", "20"])
    try cmd.validate()
    #expect(cmd.sentParams() == ["limit": .int(20)])
}

@Test func dispatchLogRejectsANonPositiveLimit() {
    #expect(throws: (any Error).self) { try DispatchLogCommand.parse(["--limit", "0"]).validate() }
}

@Test func dispatchLogIsReachableFromTheRoot() throws {
    let parsed = try CrowCommand.parseAsRoot(["dispatch-log", "--limit", "5"])
    #expect(parsed is DispatchLogCommand)
}
