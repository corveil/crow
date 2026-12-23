import Foundation
import Testing
import ArgumentParser
@testable import CrowCLILib

/// crow#1833: `crow pr-offer list` and `crow pr-offer dismiss`.

private let session = "6F9619FF-8B86-D011-B42D-00C04FC964FF"
private let url = "https://github.com/acme/infra/pull/42"

@Test func prOfferListSendsNothingOrOneSession() throws {
    #expect(try PROfferList.parse([]).params() == [:])
    #expect(try PROfferList.parse(["--session", session]).params() == ["session_id": .string(session)])
    #expect(throws: (any Error).self) { try PROfferList.parse(["--session", "not-a-uuid"]) }
}

@Test func prOfferDismissSendsTheSessionAndTheURL() throws {
    let cmd = try PROfferDismiss.parse(["--session", session, "--url", "  \(url) "])
    #expect(cmd.params() == ["session_id": .string(session), "url": .string(url)])
}

@Test func prOfferDismissNeedsASessionUUIDAndAURL() {
    #expect(throws: (any Error).self) { try PROfferDismiss.parse(["--url", url]) }
    #expect(throws: (any Error).self) { try PROfferDismiss.parse(["--session", session]) }
    #expect(throws: (any Error).self) { try PROfferDismiss.parse(["--session", "nope", "--url", url]) }
    #expect(throws: (any Error).self) { try PROfferDismiss.parse(["--session", session, "--url", "  "]) }
}

@Test func prOfferIsAGroupWithListAndDismiss() {
    let names = PROfferCommand.configuration.subcommands.map { $0.configuration.commandName }
    #expect(names == ["list", "dismiss"])
    #expect(PROfferCommand.configuration.commandName == "pr-offer")
}
