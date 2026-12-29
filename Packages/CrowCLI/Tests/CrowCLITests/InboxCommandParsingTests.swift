import ArgumentParser
import CrowIPC
import Testing
@testable import CrowCLILib

/// `crow inbox dismiss`.

@Test func inboxDismissSendsTheKindAndTheID() throws {
    #expect(try InboxDismiss.parse(["--kind", "merge_alert", "--id", " acme/api "]).params()
        == ["kind": .string("merge_alert"), "id": .string("acme/api")])
}

@Test func inboxDismissRefusesAnUnknownKindOrABadID() {
    for args in [["--kind", "session", "--id", "x"], ["--kind", "release"], ["--kind", "release", "--id", "  "],
                 ["--kind", "failing_job", "--id", "nightly"]] {
        #expect(throws: (any Error).self) { try InboxDismiss.parse(args) }
    }
}
