import Foundation
import Testing
import ArgumentParser
import CrowIPC
@testable import CrowCLILib

// MARK: - from_session (crow#1812)

// `crow send` and `crow quick-action` run inside a Crow session name it as
// their sender, so crowd counts them as the session's, never as the
// operator's touches.

private let target = "a1b2c3d4-e5f6-7890-abcd-ef1234567890"
private let manager = "00000000-0000-0000-0000-000000000000"

@Test func attentionSendNamesTheCallingSession() throws {
    let cmd = try Send.parse(["--session", target, "next step"])
    let params = cmd.params(environment: ["CROW_SESSION_ID": manager])
    #expect(params["from_session"] == .string(manager))
    #expect(params["session_id"] == .string(target))
    #expect(params["text"] == .string("next step"))
}

@Test func attentionSendOutsideASessionHasNoSender() throws {
    let cmd = try Send.parse(["--session", target, "hi"])
    #expect(cmd.params(environment: [:])["from_session"] == nil)
    #expect(cmd.params(environment: ["CROW_SESSION_ID": ""])["from_session"] == nil)
    #expect(cmd.params(environment: ["CROW_SESSION_ID": "not-a-uuid"])["from_session"] == nil,
            "a stray value is left out, not sent for crowd to refuse")
    #expect(cmd.params(environment: ["CROW_SESSION_ID": " \(manager) "])["from_session"] == .string(manager))
}

@Test func attentionQuickActionNamesTheCallingSession() throws {
    let cmd = try QuickActionCmd.parse(["--session", target, "--action", "fixChecks"])
    #expect(cmd.params(environment: ["CROW_SESSION_ID": manager]) == [
        "session_id": .string(target), "action": .string("fixChecks"), "from_session": .string(manager),
    ])
    #expect(cmd.params(environment: [:]) == ["session_id": .string(target), "action": .string("fixChecks")])
}
