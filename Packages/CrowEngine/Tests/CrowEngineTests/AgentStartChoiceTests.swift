import CrowCore
import CrowIPC
import Foundation
import Testing
@testable import CrowEngine

/// The agent, model, effort and mode New picks for a session (crow#1988).
@Suite("Agent start choice (crow#1988)")
struct AgentStartChoiceTests {
    @Test func readsTheFourParams() throws {
        let choice = try AgentStartChoice(params: [
            "agent_kind": .string(" codex "), "model": .string("gpt-x"), "effort": .string("high"),
            "permission_mode": .string("acceptEdits"), "url": .string("ignored"),
        ])
        #expect(choice == AgentStartChoice(agent: .codex, model: "gpt-x", effort: "high", permissionMode: "acceptEdits"))
        #expect(choice.setupArguments == [
            "--agent-kind", "codex", "--model", "gpt-x", "--effort", "high", "--permission-mode", "acceptEdits",
        ])
    }

    @Test func blankAndDefaultAreNoChoice() throws {
        let choice = try AgentStartChoice(params: [
            "agent_kind": .null, "model": .string("Default"), "effort": .string("  "), "permission_mode": .string(""),
        ])
        #expect(choice.isEmpty)
        #expect(choice.setupArguments.isEmpty)
        // A permission mode is really called default.
        #expect(try AgentStartChoice(params: ["permission_mode": .string("default")]).permissionMode == "default")
    }

    @Test func refusesWhatWouldReadAsAFlagOrBreakALine() {
        let bad: [JSONValue] = [.int(3), .string("--dangerously"), .string("a\nb"), .string(String(repeating: "x", count: 201))]
        for value in bad {
            #expect(throws: AgentStartChoice.Invalid.self, "\(value)") { try AgentStartChoice(params: ["model": value]) }
        }
    }

    @Test func aTerminalSessionRefusesWhatItWouldDrop() throws {
        try AgentStartChoice(agent: .codex).check(agent: .codex, runtime: .terminal)
        for choice in [AgentStartChoice(model: "opus"), AgentStartChoice(effort: "high"), AgentStartChoice(permissionMode: "auto")] {
            #expect(throws: AgentStartChoice.Invalid.self) { try choice.check(agent: .claudeCode, runtime: .terminal) }
            try choice.check(agent: .claudeCode, runtime: .sdk)
        }
    }

    @Test func anUnknownEffortOrModeIsRefused() {
        #expect(throws: AgentStartChoice.Invalid.self) {
            try AgentStartChoice(effort: "enormous").check(agent: .claudeCode, runtime: .sdk)
        }
        // Not one New or `set-agent-options` offers.
        #expect(throws: AgentStartChoice.Invalid.self) {
            try AgentStartChoice(permissionMode: "bypassPermissions").check(agent: .claudeCode, runtime: .sdk)
        }
    }

    /// crow#2039: `create-manager --agent opencode --permission-mode auto`
    /// needs the operator's own choice, and the refusal names it.
    @Test func openCodeTakesAutoOnlyByTheOperatorsChoice() throws {
        let auto = AgentStartChoice(permissionMode: "auto")
        #expect(!AgentStartChoice.startModes(for: .openCode).contains("auto"))
        let refusal = #expect(throws: AgentStartChoice.Invalid.self) {
            try auto.check(agent: .openCode, runtime: .sdk)
        }
        #expect(refusal?.message.contains("--opencode-managers-without-asking true") == true)
        #expect(AgentStartChoice.startModes(for: .openCode, withoutAsking: true).contains("auto"))
        try auto.check(agent: .openCode, runtime: .sdk, withoutAsking: true)
        for mode in ["plan", "default", "acceptEdits"] {
            try AgentStartChoice(permissionMode: mode).check(agent: .openCode, runtime: .sdk)
        }
    }

    @Test func itIsKeptOnTheSession() {
        var session = Session(name: "x", agentKind: .codex, agentRuntime: .sdk)
        AgentStartChoice(model: "gpt-x", effort: "high", permissionMode: "auto").apply(to: &session)
        #expect(session.currentAgentModel == "gpt-x")
        #expect(session.currentAgentEffort == "high")
        #expect(session.agentPermissionMode == "auto")
        AgentStartChoice().apply(to: &session)
        #expect(session.currentAgentModel == "gpt-x", "no choice changes nothing")
    }

    // MARK: - A child's cap

    @Test func aChildMayAskForLessThanItsParentNeverMore() throws {
        var parent = Session(name: "parent", agentKind: .claudeCode, agentRuntime: .sdk)
        parent.agentPermissionMode = "acceptEdits"
        for mode in ["plan", "default", "acceptEdits"] {
            #expect(try ChildSpawn.permissionMode(asked: mode, parent: parent, config: AppConfig()) == mode)
        }
        #expect(throws: ChildSpawnRefusal.self) {
            try ChildSpawn.permissionMode(asked: "auto", parent: parent, config: AppConfig())
        }
        // No parent: the operator's own pick.
        #expect(try ChildSpawn.permissionMode(asked: "auto", parent: nil, config: AppConfig()) == "auto")
        #expect(try ChildSpawn.permissionMode(asked: nil, parent: parent, config: AppConfig()) == "plan")
    }

    @Test func aModelAskedForLeavesTheParentsEffortBehind() {
        var parent = Session(name: "parent", agentKind: .claudeCode, agentRuntime: .sdk)
        parent.chooseAgentOptions(model: "opus", effort: "max")
        #expect(ChildSpawn.inheritedOptions(parent: parent) == ("opus", "max"))
        #expect(ChildSpawn.inheritedOptions(parent: parent, choice: AgentStartChoice(model: "haiku")) == ("haiku", nil))
        #expect(ChildSpawn.inheritedOptions(parent: parent, choice: AgentStartChoice(effort: "low")) == ("opus", "low"))
        #expect(ChildSpawn.inheritedOptions(parent: parent, agent: .codex) == (nil, nil))
    }
}
