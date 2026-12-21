import Foundation
import Testing
import ArgumentParser
@testable import CrowCLILib

// MARK: - Settled sessions (crow#1827)

private let validUUID = "b7c1e2d3-4f5a-6789-abcd-0123456789ab"

@Test func settleAndUnsettleTakeASession() throws {
    #expect(try SettleSession.parse(["--session", validUUID]).session == validUUID)
    #expect(try UnsettleSession.parse(["--session", validUUID]).session == validUUID)
    #expect(throws: (any Error).self) { _ = try SettleSession.parse([]) }
    #expect(throws: (any Error).self) { _ = try SettleSession.parse(["--session", "nope"]) }
    #expect(throws: (any Error).self) { _ = try UnsettleSession.parse(["--session", "nope"]) }
}

@Test func setAutoSettleTakesOnOrOff() throws {
    #expect(try SetAutoSettle.parse(["--session", validUUID, "on"]).state == "on")
    #expect(try SetAutoSettle.parse(["--session", validUUID, "OFF"]).state == "OFF")
    #expect(SetAutoSettle.enabled("on") == true)
    #expect(SetAutoSettle.enabled("true") == true)
    #expect(SetAutoSettle.enabled("Off") == false)
    #expect(SetAutoSettle.enabled("false") == false)
    #expect(SetAutoSettle.enabled("maybe") == nil)
    #expect(throws: (any Error).self) { _ = try SetAutoSettle.parse(["--session", validUUID, "maybe"]) }
    #expect(throws: (any Error).self) { _ = try SetAutoSettle.parse(["--session", validUUID]) }
    #expect(throws: (any Error).self) { _ = try SetAutoSettle.parse(["--session", "nope", "on"]) }
}

@Test func theSettleVerbsRouteFromRoot() throws {
    #expect(try CrowCommand.parseAsRoot(["settle-session", "--session", validUUID]) is SettleSession)
    #expect(try CrowCommand.parseAsRoot(["unsettle-session", "--session", validUUID]) is UnsettleSession)
    #expect(try CrowCommand.parseAsRoot(["set-auto-settle", "--session", validUUID, "off"]) is SetAutoSettle)
}
