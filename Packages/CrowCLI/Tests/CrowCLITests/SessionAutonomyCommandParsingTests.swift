import Foundation
import Testing
import ArgumentParser
@testable import CrowCLILib

// MARK: - The merge setting (crow#1817, crow#1977)

private let validUUID = "b7c1e2d3-4f5a-6789-abcd-0123456789ab"

@Test func mergeGateTakesAPRURL() throws {
    let cmd = try MergeGateCommand.parse(["--pr", "https://github.com/acme/api/pull/42"])
    #expect(cmd.pr == "https://github.com/acme/api/pull/42")
    #expect(throws: (any Error).self) { _ = try MergeGateCommand.parse([]) }
    #expect(throws: (any Error).self) { _ = try MergeGateCommand.parse(["--pr", "42"]) }
    #expect(throws: (any Error).self) {
        _ = try MergeGateCommand.parse(["--pr", "https://github.com/acme/api/issues/42"])
    }
}

@Test func setAutonomyTakesASettingOrClear() throws {
    for mode in ["ship", "ask", "hold", "send", "stop", "full-send", "Full-Stop", "clear"] {
        let cmd = try SetAutonomy.parse(["--session", validUUID, mode])
        #expect(cmd.mode == mode)
    }
    #expect(throws: (any Error).self) { _ = try SetAutonomy.parse(["--session", validUUID, "go"]) }
    #expect(throws: (any Error).self) { _ = try SetAutonomy.parse(["--session", validUUID]) }
    #expect(throws: (any Error).self) { _ = try SetAutonomy.parse(["--session", "not-a-uuid", "send"]) }
}

/// Inside a Crow session the payload names it as `from_session`, so crowd can
/// refuse a session loosening its own setting (crow#1817 review).
@Test func setAutonomySendsItsCallerSession() throws {
    let caller = "c0ffee00-1111-2222-3333-444455556666"
    let send = try SetAutonomy.parse(["--session", validUUID, "send"])
    #expect(send.sentParams(environment: [:]) == ["session_id": .string(validUUID), "autonomy": .string("ship")])
    #expect(send.sentParams(environment: ["CROW_SESSION_ID": caller]) == [
        "session_id": .string(validUUID), "autonomy": .string("ship"), "from_session": .string(caller),
    ])
    let clear = try SetAutonomy.parse(["--session", validUUID, "clear"])
    #expect(clear.sentParams(environment: [:])["autonomy"] == .null)
    #expect(send.sentParams(environment: ["CROW_SESSION_ID": "stale"])["from_session"] == nil)
}

/// `add-merge-label` sets Ship, so it names its caller too: a session can't
/// ship its own PR that way either.
@Test func addMergeLabelSendsItsCallerSession() throws {
    let caller = "c0ffee00-1111-2222-3333-444455556666"
    let cmd = try AddMergeLabel.parse(["--session", validUUID])
    #expect(cmd.sentParams(environment: [:]) == ["session_id": .string(validUUID)])
    #expect(cmd.sentParams(environment: ["CROW_SESSION_ID": caller]) == [
        "session_id": .string(validUUID), "from_session": .string(caller),
    ])
}

@Test func markWIPTakesASession() throws {
    #expect(try MarkWIP.parse(["--session", validUUID]).session == validUUID)
    #expect(throws: (any Error).self) { _ = try MarkWIP.parse([]) }
    #expect(throws: (any Error).self) { _ = try MarkWIP.parse(["--session", "nope"]) }
}

@Test func theModeVerbsRouteFromRoot() throws {
    #expect(try CrowCommand.parseAsRoot(["merge-gate", "--pr", "https://github.com/a/b/pull/1"]) is MergeGateCommand)
    #expect(try CrowCommand.parseAsRoot(["set-autonomy", "--session", validUUID, "stop"]) is SetAutonomy)
    #expect(try CrowCommand.parseAsRoot(["mark-wip", "--session", validUUID]) is MarkWIP)
}

@Test func newSessionTakesASetting() throws {
    #expect(try NewSession.parse(["--name", "x", "--autonomy", "send"]).autonomy == "send")
    #expect(try NewSession.parse(["--name", "x"]).autonomy == nil)
    #expect(throws: (any Error).self) { _ = try NewSession.parse(["--name", "x", "--autonomy", "maybe"]) }
    #expect(throws: (any Error).self) {
        _ = try NewSession.parse(["--name", "x", "--kind", "manager", "--autonomy", "stop"])
    }
    // The setting rides the new-session payload, beside crow#1820's caller.
    let stop = try NewSession.parse(["--name", "x", "--autonomy", "stop"])
    #expect(stop.sentParams(environment: [:]) == ["name": .string("x"), "autonomy": .string("hold")])
    #expect(stop.sentParams(environment: ["CROW_SESSION_ID": validUUID])["autonomy"] == .string("hold"))
    #expect(try NewSession.parse(["--name", "x"]).sentParams(environment: [:])["autonomy"] == nil)
}

@Test func workspaceDefaultMergeMapsToParams() throws {
    let cmd = try WorkspaceEdit.parse(["--workspace", "Acme", "--default-merge", "hold"])
    #expect(cmd.fields.hasAnyField)
    #expect(try cmd.fields.paramsJSON()["default_merge"] == .string("hold"))
    let clear = try WorkspaceEdit.parse(["--workspace", "Acme", "--clear-default-merge"])
    #expect(clear.fields.hasAnyField)
    #expect(try clear.fields.paramsJSON()["clear_default_merge"] == .bool(true))
    #expect(throws: (any Error).self) {
        _ = try WorkspaceEdit.parse(["--workspace", "Acme", "--default-merge", "maybe"])
    }
    #expect(throws: (any Error).self) {
        _ = try WorkspaceEdit.parse(["--workspace", "Acme", "--default-merge", "ask", "--clear-default-merge"])
    }
}

/// `--full-send-repo` is `--ship-repo`'s older name, and still works.
@Test(arguments: ["ship", "full-send"])
func workspaceShipRepoFlagsMapToParams(_ name: String) throws {
    let cmd = try WorkspaceEdit.parse([
        "--workspace", "Acme", "--\(name)-repo", "acme/docs", "--\(name)-repo", "tools/*",
    ])
    #expect(cmd.fields.hasAnyField)
    let params = try cmd.fields.paramsJSON()
    #expect(params["full_send_repos"] == .array([.string("acme/docs"), .string("tools/*")]))
    #expect(params["clear_full_send_repos"] == nil)

    let clear = try WorkspaceEdit.parse(["--workspace", "Acme", "--clear-\(name)-repos"])
    #expect(clear.fields.hasAnyField)
    let clearParams = try clear.fields.paramsJSON()
    #expect(clearParams["clear_full_send_repos"] == .bool(true))
    #expect(clearParams["full_send_repos"] == nil)
}
