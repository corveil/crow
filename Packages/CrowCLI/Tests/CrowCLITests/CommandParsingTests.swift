import Foundation
import Testing
import ArgumentParser
@testable import CrowCLILib

// MARK: - Command Argument Parsing Tests

private let validUUID = "a1b2c3d4-e5f6-7890-abcd-ef1234567890"

@Test func hookEventCmdParsesValidArgs() throws {
    let cmd = try HookEventCmd.parse(["--session", validUUID, "--event", "Stop"])
    #expect(cmd.session == validUUID)
    #expect(cmd.event == "Stop")
}

@Test func hookEventCmdRejectsInvalidUUID() {
    // Validation functions are tested directly (matching existing ValidationTests pattern)
    #expect(throws: (any Error).self) {
        try validateUUID("not-a-uuid", label: "session UUID")
    }
}

@Test func newSessionParsesManagerKind() throws {
    let cmd = try NewSession.parse(["--name", "Manager 2", "--kind", "manager"])
    #expect(cmd.name == "Manager 2")
    #expect(cmd.kind == "manager")
    try cmd.validate()
}

@Test func newSessionDefaultsToNoKind() throws {
    let cmd = try NewSession.parse(["--name", "feature"])
    #expect(cmd.kind == nil)
    try cmd.validate()
}

@Test func newSessionRejectsInvalidKind() {
    // ArgumentParser runs validate() during parse, so an invalid kind throws here.
    #expect(throws: (any Error).self) {
        _ = try NewSession.parse(["--name", "x", "--kind", "bogus"])
    }
}

@Test func newSessionRejectsReviewAndJobKinds() {
    // Review and job sessions need dedicated setup flows, so new-session only
    // accepts work and manager.
    for kind in ["review", "job"] {
        #expect(throws: (any Error).self) {
            _ = try NewSession.parse(["--name", "x", "--kind", kind])
        }
    }
}

@Test func newSessionParsesExploreFlag() throws {
    let cmd = try NewSession.parse(["--name", "explore-ticket", "--explore"])
    #expect(cmd.explore == true)
    try cmd.validate()
}

@Test func newSessionExploreDefaultsOff() throws {
    let cmd = try NewSession.parse(["--name", "feature"])
    #expect(cmd.explore == false)
}

@Test func newSessionRejectsExploreOnManagerKind() {
    #expect(throws: (any Error).self) {
        _ = try NewSession.parse(["--name", "Manager 2", "--kind", "manager", "--explore"])
    }
}

@Test func newSessionCascadeIsAWorkSessionsAlone() throws {
    let cmd = try NewSession.parse(["--name", "x", "--cascade"])
    #expect(cmd.sentParams(environment: [:]) == ["name": .string("x"), "cascade": .bool(true)])
    for other in [["--kind", "manager"], ["--explore"]] {
        #expect(throws: (any Error).self) { _ = try NewSession.parse(["--name", "x", "--cascade"] + other) }
    }
}

// #1622: the runtime choice at creation, and the SDK launch verb.

@Test func newSessionParsesRuntime() throws {
    for runtime in ["terminal", "sdk"] {
        let cmd = try NewSession.parse(["--name", "x", "--runtime", runtime])
        #expect(cmd.runtime == runtime)
    }
    #expect(try NewSession.parse(["--name", "x"]).runtime == nil)
}

/// crow#1820: run inside a Crow session (a Manager's /crow-workspace runs
/// setup.sh, which runs this), `new-session` names that session as
/// `from_session`. Outside one, or with a stale non-UUID value, it sends none.
@Test func newSessionSendsTheCallingSession() throws {
    let caller = "6F9619FF-8B86-D011-B42D-00C04FC964FF"
    let cmd = try NewSession.parse(["--name", "feature", "--explore"])
    #expect(cmd.sentParams(environment: ["CROW_SESSION_ID": caller]) == [
        "name": .string("feature"), "explore": .bool(true), "from_session": .string(caller),
    ])
    #expect(cmd.sentParams(environment: [:]) == ["name": .string("feature"), "explore": .bool(true)])
    #expect(cmd.sentParams(environment: ["CROW_SESSION_ID": "stale"])["from_session"] == nil)
}

/// crow#1935: the key that makes `new-session` safe to repeat.
@Test func newSessionSendsItsRequestKey() throws {
    let key = "6F9619FF-8B86-D011-B42D-00C04FC964FF"
    let cmd = try NewSession.parse(["--name", "x", "--request-key", key])
    #expect(cmd.sentParams(environment: [:]) == ["name": .string("x"), "request_key": .string(key)])
    #expect(throws: (any Error).self) { try NewSession.parse(["--name", "x", "--request-key", "again"]) }
}

@Test func newSessionRejectsOtherRuntimes() {
    for runtime in ["tmux", "SDK", ""] {
        #expect(throws: (any Error).self) {
            _ = try NewSession.parse(["--name", "x", "--runtime", runtime])
        }
    }
    #expect(throws: (any Error).self) {
        _ = try NewSession.parse(["--name", "Manager 2", "--kind", "manager", "--runtime", "sdk"])
    }
}

@Test func newSessionHelpListsBothRuntimes() {
    let help = NewSession.helpMessage()
    #expect(help.contains("--runtime"))
    #expect(help.contains("terminal") && help.contains("sdk"))
}

@Test func startAgentParsesArgs() throws {
    let bare = try StartAgent.parse(["--session", validUUID])
    #expect(bare.session == validUUID && bare.promptFile == nil && bare.prompt == nil)
    let file = try StartAgent.parse(["--session", validUUID, "--prompt-file", "-"])
    #expect(file.promptFile == "-")
    let text = try StartAgent.parse(["--session", validUUID, "--prompt", "Fix the bug"])
    #expect(text.prompt == "Fix the bug")
    let help = StartAgent.helpMessage()
    for flag in ["--session", "--prompt-file", "--prompt"] { #expect(help.contains(flag)) }
}

@Test func startAgentRejectsBadArgs() {
    #expect(throws: (any Error).self) { _ = try StartAgent.parse([]) }
    #expect(throws: (any Error).self) { _ = try StartAgent.parse(["--session", "not-a-uuid"]) }
    #expect(throws: (any Error).self) {
        _ = try StartAgent.parse(["--session", validUUID, "--prompt-file", "/tmp/p.md", "--prompt", "x"])
    }
}

/// crow#1872 review: every effort crowd takes, Codex's `none` and `minimal`
/// included, reaches crowd, which checks it against the session's agent.
@Test func setAgentOptionsPassesEveryAgentsEffortToCrowd() throws {
    let codex = ["none", "minimal", "low", "medium", "high", "xhigh"]
    let claude = ["low", "medium", "high", "xhigh", "max"]
    for effort in Set(codex + claude + ["default"]) {
        let cmd = try SetAgentOptions.parse(["--session", validUUID, "--effort", effort])
        #expect(cmd.params["effort"] == .string(effort))
    }
    #expect(try SetAgentOptions.parse(["--session", validUUID, "--ultracode", "false"]).params["ultracode"] == .bool(false))
    #expect(SetAgentOptions.helpMessage(columns: 1000).contains("none, minimal, low, medium, high or xhigh"))
    #expect(throws: (any Error).self) { _ = try SetAgentOptions.parse(["--session", validUUID, "--effort", " "]) }
    #expect(throws: (any Error).self) { _ = try SetAgentOptions.parse(["--session", validUUID]) }
    #expect(throws: (any Error).self) {
        _ = try SetAgentOptions.parse(["--session", validUUID, "--permission-mode", "plan"])
    }
}

@Test func setStatusParsesArgs() throws {
    let cmd = try SetStatus.parse(["--session", validUUID, "active"])
    #expect(cmd.session == validUUID)
    #expect(cmd.status == "active")
}

@Test func setStatusRejectsInvalidStatus() {
    #expect(throws: (any Error).self) {
        try validateSessionStatus("invalid-status")
    }
}

@Test func handoffAgentParsesArgs() throws {
    let cmd = try HandoffAgent.parse([
        "--session", validUUID, "--agent", "cursor", "--note", "hit credit limit",
    ])
    #expect(cmd.session == validUUID)
    #expect(cmd.agent == "cursor")
    #expect(cmd.note == "hit credit limit")
    try cmd.validate()
}

@Test func handoffAgentRejectsEmptyAgent() {
    #expect(throws: (any Error).self) {
        let cmd = try HandoffAgent.parse(["--session", validUUID, "--agent", "  "])
        try cmd.validate()
    }
}

@Test func handoffAgentRejectsInvalidUUID() {
    #expect(throws: (any Error).self) {
        let cmd = try HandoffAgent.parse(["--session", "not-a-uuid", "--agent", "cursor"])
        try cmd.validate()
    }
}

@Test func setRuntimeParsesArgs() throws {
    let cmd = try SetRuntime.parse(["--session", validUUID, "sdk"])
    #expect(cmd.session == validUUID)
    #expect(cmd.runtime == "sdk")
    #expect(cmd.force == false)
    try cmd.validate()

    let forced = try SetRuntime.parse(["--session", validUUID, "terminal", "--force"])
    #expect(forced.runtime == "terminal")
    #expect(forced.force)
    try forced.validate()
}

/// The switch's worst case (an agent that won't exit, a runner that won't
/// start, the rollback) is about 45 s; the default 30 s would report a timeout
/// on a switch still running (crow#1624). The web uses the same 90 s.
@Test func setRuntimeWaitsLongerThanTheDefaultDeadline() {
    #expect(SetRuntime.clientTimeoutSeconds == 90)
}

@Test func setRuntimeRejectsUnknownRuntimesAndBadUUIDs() {
    #expect(throws: (any Error).self) {
        let cmd = try SetRuntime.parse(["--session", validUUID, "tmux"])
        try cmd.validate()
    }
    #expect(throws: (any Error).self) {
        let cmd = try SetRuntime.parse(["--session", validUUID, "SDK"])
        try cmd.validate()
    }
    #expect(throws: (any Error).self) {
        let cmd = try SetRuntime.parse(["--session", "not-a-uuid", "sdk"])
        try cmd.validate()
    }
    #expect(throws: (any Error).self) {
        _ = try SetRuntime.parse(["--session", validUUID])
    }
}

@Test func addLinkParsesAllArgs() throws {
    let cmd = try AddLink.parse(["--session", validUUID, "--label", "PR", "--url", "https://example.com", "--type", "pr"])
    #expect(cmd.session == validUUID)
    #expect(cmd.label == "PR")
    #expect(cmd.url == "https://example.com")
    #expect(cmd.type == "pr")
}

@Test func addLinkDefaultTypeIsCustom() throws {
    let cmd = try AddLink.parse(["--session", validUUID, "--label", "Docs", "--url", "https://docs.com"])
    #expect(cmd.type == "custom")
}

// crow#1757: a secondary link is a page the session produced or pointed at.
@Test func addLinkSecondaryFlag() throws {
    let cmd = try AddLink.parse(["--session", validUUID, "--label", "Dash", "--url", "https://d.com", "--secondary"])
    #expect(cmd.secondary)
    #expect(cmd.type == "custom")
    try cmd.validate()
    let plain = try AddLink.parse(["--session", validUUID, "--label", "Dash", "--url", "https://d.com"])
    #expect(!plain.secondary)
}

@Test func addLinkSecondaryRejectsNonCustomType() {
    #expect(throws: (any Error).self) {
        let cmd = try AddLink.parse([
            "--session", validUUID, "--label", "PR", "--url", "https://g.com/pull/1", "--type", "pr", "--secondary",
        ])
        try cmd.validate()
    }
}

@Test func editLinkPinnedAndHiddenAreMutations() throws {
    let pin = try EditLink.parse(["--session", validUUID, "--id", validUUID, "--pinned", "true"])
    #expect(pin.pinned == true)
    try pin.validate()
    let hide = try EditLink.parse(["--session", validUUID, "--id", validUUID, "--hidden", "false"])
    #expect(hide.hidden == false)
    try hide.validate()
}

@Test func editLinkParsesAllArgs() throws {
    let cmd = try EditLink.parse([
        "--session", validUUID,
        "--id", validUUID,
        "--label", "PR #42",
        "--new-url", "https://example.com/pr/42",
        "--type", "pr",
    ])
    #expect(cmd.session == validUUID)
    #expect(cmd.id == validUUID)
    #expect(cmd.label == "PR #42")
    #expect(cmd.newUrl == "https://example.com/pr/42")
    #expect(cmd.type == "pr")
    try cmd.validate()
}

@Test func editLinkSelectsByUrl() throws {
    let cmd = try EditLink.parse(["--session", validUUID, "--url", "https://old.com", "--label", "Renamed"])
    #expect(cmd.url == "https://old.com")
    #expect(cmd.label == "Renamed")
    try cmd.validate()
}

@Test func editLinkRequiresSelector() {
    // Neither --id nor --url provided: cannot identify the link.
    #expect(throws: (any Error).self) {
        let cmd = try EditLink.parse(["--session", validUUID, "--label", "x"])
        try cmd.validate()
    }
}

@Test func editLinkRequiresMutation() {
    // A selector but no field to change is a no-op the CLI rejects.
    #expect(throws: (any Error).self) {
        let cmd = try EditLink.parse(["--session", validUUID, "--id", validUUID])
        try cmd.validate()
    }
}

@Test func editLinkRejectsBlankLabel() {
    // An empty/whitespace label would wipe the display text.
    #expect(throws: (any Error).self) {
        let cmd = try EditLink.parse(["--session", validUUID, "--id", validUUID, "--label", "  "])
        try cmd.validate()
    }
}

@Test func editLinkRejectsBlankNewUrl() {
    // An empty --new-url would break URL-keyed consumers, so reject it.
    #expect(throws: (any Error).self) {
        let cmd = try EditLink.parse(["--session", validUUID, "--id", validUUID, "--new-url", ""])
        try cmd.validate()
    }
}

@Test func editLinkRejectsInvalidType() {
    #expect(throws: (any Error).self) {
        let cmd = try EditLink.parse(["--session", validUUID, "--id", validUUID, "--type", "bogus"])
        try cmd.validate()
    }
}

@Test func editLinkRejectsInvalidUUID() {
    #expect(throws: (any Error).self) {
        let cmd = try EditLink.parse(["--session", validUUID, "--id", "not-a-uuid", "--label", "x"])
        try cmd.validate()
    }
}

// MARK: - set-ticket --priority + set-goal (#696)

@Test func setTicketParsesPriority() throws {
    let cmd = try SetTicket.parse(["--session", validUUID, "--priority", "high"])
    #expect(cmd.session == validUUID)
    try cmd.validate() // --priority alone satisfies the has-field rule
}

@Test func setTicketAcceptsCaseInsensitivePriority() throws {
    let cmd = try SetTicket.parse(["--session", validUUID, "--priority", "Highest"])
    try cmd.validate()
}

@Test func setTicketRejectsBogusPriority() {
    #expect(throws: (any Error).self) {
        let cmd = try SetTicket.parse(["--session", validUUID, "--priority", "urgent"])
        try cmd.validate()
    }
}

@Test func setGoalParsesGoal() throws {
    let cmd = try SetGoal.parse(["--session", validUUID, "--goal", "Q3 latency KPI"])
    #expect(cmd.session == validUUID)
    try cmd.validate()
}

@Test func setGoalParsesClear() throws {
    let cmd = try SetGoal.parse(["--session", validUUID, "--clear"])
    try cmd.validate()
}

@Test func setGoalRejectsGoalWithClear() {
    #expect(throws: (any Error).self) {
        let cmd = try SetGoal.parse(["--session", validUUID, "--goal", "x", "--clear"])
        try cmd.validate()
    }
}

@Test func setGoalRejectsNoArgs() {
    #expect(throws: (any Error).self) {
        let cmd = try SetGoal.parse(["--session", validUUID])
        try cmd.validate()
    }
}

@Test func setGoalRejectsInvalidUUID() {
    #expect(throws: (any Error).self) {
        let cmd = try SetGoal.parse(["--session", "not-a-uuid", "--goal", "x"])
        try cmd.validate()
    }
}

// MARK: - transition-ticket (#529)

@Test func transitionTicketParsesValidArgs() throws {
    let cmd = try TransitionTicket.parse(["--session", validUUID, "--to", "inProgress"])
    #expect(cmd.session == validUUID)
    #expect(cmd.to == "inProgress")
    try cmd.validate()
}

@Test func transitionTicketAcceptsCaseInsensitiveStatus() throws {
    let cmd = try TransitionTicket.parse(["--session", validUUID, "--to", "INREVIEW"])
    try cmd.validate()
}

@Test func transitionTicketRejectsUnknownStatus() {
    #expect(throws: (any Error).self) {
        let cmd = try TransitionTicket.parse(["--session", validUUID, "--to", "backlog"])
        try cmd.validate()
    }
}

@Test func transitionTicketRejectsInvalidUUID() {
    #expect(throws: (any Error).self) {
        let cmd = try TransitionTicket.parse(["--session", "not-a-uuid", "--to", "done"])
        try cmd.validate()
    }
}

private let otherUUID = "bbbbbbbb-bbbb-bbbb-bbbb-bbbbbbbbbbbb"

@Test func reorderManagerParsesBefore() throws {
    let cmd = try ReorderManager.parse(["--session", validUUID, "--before", otherUUID])
    try cmd.validate()
    #expect(cmd.session == validUUID)
    #expect(cmd.before == otherUUID)
    #expect(cmd.after == nil)
}

@Test func reorderManagerParsesAfter() throws {
    let cmd = try ReorderManager.parse(["--session", validUUID, "--after", otherUUID])
    try cmd.validate()
    #expect(cmd.after == otherUUID)
    #expect(cmd.before == nil)
}

@Test func reorderManagerRequiresExactlyOneAnchor() {
    #expect(throws: (any Error).self) {
        let cmd = try ReorderManager.parse(["--session", validUUID])
        try cmd.validate()
    }
    #expect(throws: (any Error).self) {
        let cmd = try ReorderManager.parse([
            "--session", validUUID, "--before", otherUUID, "--after", otherUUID,
        ])
        try cmd.validate()
    }
}

@Test func reorderManagerRejectsInvalidUUID() {
    #expect(throws: (any Error).self) {
        let cmd = try ReorderManager.parse(["--session", "not-a-uuid", "--before", otherUUID])
        try cmd.validate()
    }
}

// MARK: - find-session (CROW-1476)

@Test func findSessionParsesAgentSession() throws {
    let cmd = try FindSession.parse(["--agent-session", "0b1e2d3c"])
    #expect(cmd.agentSession == "0b1e2d3c")
}

@Test func findSessionRequiresANonEmptyAgentSession() {
    #expect(throws: (any Error).self) { _ = try FindSession.parse([]) }
    #expect(throws: (any Error).self) { _ = try FindSession.parse(["--agent-session", "  "]) }
    #expect(throws: (any Error).self) { _ = try FindSession.parse(["--request-key", "again"]) }
    #expect(throws: (any Error).self) {
        _ = try FindSession.parse(["--agent-session", "0b1e2d3c", "--request-key", UUID().uuidString])
    }
}

/// setup.sh's lookup after a lost `new-session` reply (crow#1935).
@Test func findSessionParsesARequestKey() throws {
    let key = UUID().uuidString
    #expect(try FindSession.parse(["--request-key", key]).requestKey == key)
}
