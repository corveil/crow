import ArgumentParser
import Foundation
import Testing
@testable import CrowCLILib

@Test func webDiagTailParsesEveryFilter() throws {
    let cmd = try WebDiagTail.parse(["--client", "k3x9", "--since", "10m", "--type", "snapshot", "--limit", "50"])
    #expect(cmd.client == "k3x9")
    #expect(cmd.since == "10m")
    #expect(cmd.type == "snapshot")
    #expect(cmd.limit == 50)
    try cmd.validate()
}

@Test func webDiagTailTakesNoArguments() throws {
    let cmd = try WebDiagTail.parse([])
    #expect(cmd.client == nil && cmd.since == nil && cmd.type == nil && cmd.limit == nil)
    try cmd.validate()
}

@Test func webDiagTailAcceptsAnISO8601Since() throws {
    try WebDiagTail.parse(["--since", "2026-12-20T10:00:00Z"]).validate()
    try WebDiagTail.parse(["--since", "2026-12-20T10:00:00.250Z"]).validate()
}

@Test func webDiagTailRejectsABadSinceOrLimit() {
    #expect(throws: (any Error).self) { try WebDiagTail.parse(["--since", "yesterday"]).validate() }
    #expect(throws: (any Error).self) { try WebDiagTail.parse(["--since", "10w"]).validate() }
    #expect(throws: (any Error).self) { try WebDiagTail.parse(["--limit", "0"]).validate() }
}

@Test func webDiagIsReachableFromTheRoot() throws {
    let parsed = try CrowCommand.parseAsRoot(["web-diag", "tail", "--since", "2h"])
    #expect(parsed is WebDiagTail)
}
