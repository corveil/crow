import ArgumentParser
import Testing
import CrowCore
@testable import CrowCLILib

// MARK: - `crow agents` command parsing (CROW-811)

@Test func agentsGroupRoutesToSubcommands() throws {
    let list = try Agents.parseAsRoot(["list"])
    #expect(list is AgentsList)
    let set = try Agents.parseAsRoot(["set", "--default", "codex"])
    #expect(set is AgentsSet)
}

/// A command that compiles and tests green is still unreachable until it is
/// registered on the root command.
@Test func rootCommandRegistersAgentsGroup() {
    let names = CrowCommand.configuration.subcommands.map { $0.configuration.commandName }
    #expect(names.contains("agents"))
}

// MARK: - list

@Test func agentsListParsesWithoutFlags() throws {
    _ = try AgentsList.parse([])
}

@Test func agentsListTakesNoFlags() {
    #expect(throws: (any Error).self) { _ = try AgentsList.parse(["--default", "codex"]) }
}

// MARK: - set: flags

/// Pins the `.customLong("default")` workaround — `default` is a Swift keyword, so
/// the property can't carry the flag name and a rename would silently change the
/// CLI surface.
@Test func agentsSetDefaultFlagIsSpelledDefault() throws {
    let cmd = try AgentsSet.parse(["--default", "codex"])
    #expect(cmd.defaultAgent == "codex")
    try cmd.validate()
}

@Test func agentsSetParsesEveryRoleFlag() throws {
    let cmd = try AgentsSet.parse([
        "--work", "codex", "--review", "cursor", "--job", "opencode", "--manager", "claude-code",
    ])
    #expect(cmd.work == "codex")
    #expect(cmd.review == "cursor")
    #expect(cmd.job == "opencode")
    #expect(cmd.manager == "claude-code")
    try cmd.validate()
}

/// An omitted role stays nil so the handler leaves the stored value alone — the
/// reason these are optionals rather than defaulted strings.
@Test func agentsSetLeavesOmittedRolesNil() throws {
    let cmd = try AgentsSet.parse(["--review", "codex"])
    #expect(cmd.review == "codex")
    #expect(cmd.work == nil)
    #expect(cmd.job == nil)
    #expect(cmd.manager == nil)
    #expect(cmd.defaultAgent == nil)
    #expect(cmd.clear.isEmpty)
    try cmd.validate()
}

@Test func agentsSetParsesRepeatableClear() throws {
    let cmd = try AgentsSet.parse(["--clear", "work", "--clear", "job"])
    #expect(cmd.clear == [.work, .job])
    try cmd.validate()
}

/// `--clear` parses into the model enum, so every role is accepted and the CLI
/// never carries its own copy of the role list.
@Test func agentsSetAcceptsEveryRoleForClear() throws {
    for role in SessionKind.allCases {
        let cmd = try AgentsSet.parse(["--clear", role.rawValue])
        #expect(cmd.clear == [role])
        try cmd.validate()
    }
}

@Test func agentsSetRejectsAnUnknownClearRole() {
    #expect(throws: (any Error).self) { _ = try AgentsSet.parse(["--clear", "deploy"]) }
}

/// Repeats collapse and the list is emitted in declaration order — the server is
/// idempotent either way, but a duplicated echo in an error message reads like a bug.
@Test func agentsSetDedupesAndOrdersClearOnTheWire() throws {
    let cmd = try AgentsSet.parse([
        "--clear", "job", "--clear", "work", "--clear", "job",
    ])
    try cmd.validate()
    #expect(cmd.sentParams()["clear"] == .array([.string("work"), .string("job")]))
}

// MARK: - set: rejections

@Test func agentsSetRejectsNoFlags() {
    #expect(setParseError([]).contains("Nothing to set"))
}

/// The conflict check has to run before the generic "nothing to set" guard —
/// otherwise this call satisfies emptiness and the message never mentions --clear.
@Test func agentsSetRejectsClearAndSetOfTheSameRole() {
    let message = setParseError(["--review", "codex", "--clear", "review"])
    #expect(message.contains("review"))
    #expect(message.contains("--clear"))
}

@Test func agentsSetAllowsClearAndSetOfDifferentRoles() throws {
    let cmd = try AgentsSet.parse(["--work", "codex", "--clear", "review"])
    try cmd.validate()
}

@Test func agentsSetRejectsABlankKind() {
    #expect(setParseError(["--work", "   "]).contains("--work"))
    #expect(setParseError(["--default", ""]).contains("--default"))
}

/// A shell-quoting slip shouldn't come back as "'codex ' is not an available
/// agent" — an error pointing at availability when the problem is a stray space
/// (#886 review). Trimming happens before both the blank check and the send, so
/// validation and the wire payload can't disagree.
@Test func agentsSetTrimsSurroundingWhitespaceFromKinds() throws {
    let cmd = try AgentsSet.parse([
        "--default", " codex ", "--work", "codex\t", "--review", "  cursor",
    ])
    try cmd.validate()
    #expect(cmd.sentParams()["default_agent_kind"] == .string("codex"))
    #expect(cmd.sentParams()["by_kind"] == .object([
        "work": .string("codex"), "review": .string("cursor"),
    ]))
}

/// The registry gate is server-side by design: the valid set is whatever crowd
/// registered at boot, and `AgentKind` is an open struct with no case list to
/// check against. So an arbitrary kind parses locally and is rejected by the
/// daemon, not here.
@Test func agentsSetAcceptsAnArbitraryKindStringLocally() throws {
    let cmd = try AgentsSet.parse(["--work", "totally-made-up"])
    try cmd.validate()
}

// MARK: - set: SDK runtime flag (#1614)

@Test func agentsSetParsesTheSDKRuntimeFlag() throws {
    let on = try AgentsSet.parse(["--sdk-runtime", "true"])
    #expect(on.sdkRuntime == true)
    #expect(on.sentParams() == ["sdk_runtime_enabled": .bool(true)])

    let off = try AgentsSet.parse(["--sdk-runtime", "false"])
    #expect(off.sentParams() == ["sdk_runtime_enabled": .bool(false)])
}

@Test func agentsSetParsesTheWorkRuntime() throws {
    for runtime in AgentRuntime.allCases {
        let cmd = try AgentsSet.parse(["--work-runtime", runtime.rawValue])
        #expect(cmd.workRuntime == runtime)
        #expect(cmd.sentParams() == [
            "sdk_runtime_by_kind": .object(["work": .string(runtime.rawValue)])
        ])
    }
}

/// `--manager-runtime` (crow#1634) goes in the same `sdk_runtime_by_kind`
/// object as `--work-runtime`, alone or with it.
@Test func agentsSetParsesTheManagerRuntime() throws {
    for runtime in AgentRuntime.allCases {
        let cmd = try AgentsSet.parse(["--manager-runtime", runtime.rawValue])
        try cmd.validate()
        #expect(cmd.managerRuntime == runtime)
        #expect(cmd.sentParams() == [
            "sdk_runtime_by_kind": .object(["manager": .string(runtime.rawValue)])
        ])
    }
    let both = try AgentsSet.parse(["--work-runtime", "terminal", "--manager-runtime", "sdk"])
    #expect(both.sentParams() == [
        "sdk_runtime_by_kind": .object(["work": .string("terminal"), "manager": .string("sdk")])
    ])
    #expect(setParseMessage(["--manager-runtime", "rocket"]).contains("--manager-runtime"))
}

/// Either flag alone is something to set, and they combine with the agent flags.
@Test func agentsSetCombinesRuntimeAndAgentFlags() throws {
    let cmd = try AgentsSet.parse(["--work", "codex", "--sdk-runtime", "true", "--work-runtime", "sdk"])
    #expect(cmd.sentParams() == [
        "by_kind": .object(["work": .string("codex")]),
        "sdk_runtime_enabled": .bool(true),
        "sdk_runtime_by_kind": .object(["work": .string("sdk")]),
    ])
}

/// `--sdk-continue-after-restart` (#1625) is something to set on its own.
@Test func agentsSetParsesContinueAfterRestart() throws {
    let off = try AgentsSet.parse(["--sdk-continue-after-restart", "false"])
    try off.validate()
    #expect(off.sentParams() == ["sdk_continue_after_restart": .bool(false)])
    let on = try AgentsSet.parse(["--sdk-continue-after-restart", "true"])
    #expect(on.sentParams() == ["sdk_continue_after_restart": .bool(true)])
    #expect(try AgentsSet.parse(["--work", "codex"]).sentParams()["sdk_continue_after_restart"] == nil)
    #expect(setParseMessage(["--sdk-continue-after-restart", "maybe"]).contains("maybe"))
}

/// `--sdk-prompt-suggestions` (#1734) is something to set on its own, and the
/// "nothing to set" error names it.
@Test func agentsSetParsesPromptSuggestions() throws {
    let off = try AgentsSet.parse(["--sdk-prompt-suggestions", "false"])
    try off.validate()
    #expect(off.sentParams() == ["sdk_prompt_suggestions": .bool(false)])
    let on = try AgentsSet.parse(["--sdk-prompt-suggestions", "true"])
    #expect(on.sentParams() == ["sdk_prompt_suggestions": .bool(true)])
    let both = try AgentsSet.parse(["--sdk-prompt-suggestions", "false", "--sdk-continue-after-restart", "false"])
    #expect(both.sentParams() == [
        "sdk_prompt_suggestions": .bool(false), "sdk_continue_after_restart": .bool(false),
    ])
    #expect(try AgentsSet.parse(["--work", "codex"]).sentParams()["sdk_prompt_suggestions"] == nil)
    #expect(setParseMessage(["--sdk-prompt-suggestions", "maybe"]).contains("maybe"))
    #expect(setParseError([]).contains("--sdk-prompt-suggestions"))
}

/// Running OpenCode without asking (crow#2039): each flag is something to set
/// on its own, neither is sent unless given, and "nothing to set" names both.
@Test func agentsSetParsesOpenCodeWithoutAsking() throws {
    let jobs = try AgentsSet.parse(["--opencode-jobs-without-asking", "true"])
    try jobs.validate()
    #expect(jobs.sentParams() == ["opencode_jobs_without_asking": .bool(true)])
    let managers = try AgentsSet.parse(["--opencode-managers-without-asking", "false"])
    try managers.validate()
    #expect(managers.sentParams() == ["opencode_managers_without_asking": .bool(false)])
    #expect(setParseMessage(["--opencode-managers-without-asking", "maybe"]).contains("maybe"))
    #expect(setParseError([]).contains("--opencode-jobs-without-asking"))
    #expect(setParseError([]).contains("--opencode-managers-without-asking"))
}

/// An omitted runtime flag sends nothing, so the stored value is left alone.
@Test func agentsSetLeavesTheRuntimeOutWhenNotGiven() throws {
    let cmd = try AgentsSet.parse(["--work", "codex"])
    #expect(cmd.sdkRuntime == nil)
    #expect(cmd.workRuntime == nil)
    #expect(cmd.sentParams()["sdk_runtime_enabled"] == nil)
    #expect(cmd.sentParams()["sdk_runtime_by_kind"] == nil)
}

/// Rejected by the parser, so nothing reaches the daemon and config.json is
/// untouched. The message names the flag and the valid values.
@Test func agentsSetRejectsABadSDKRuntimeValue() {
    let message = setParseMessage(["--sdk-runtime", "maybe"])
    #expect(message.contains("--sdk-runtime"))
    #expect(message.contains("maybe"))
}

@Test func agentsSetRejectsABadWorkRuntime() {
    let message = setParseMessage(["--work-runtime", "rocket"])
    #expect(message.contains("--work-runtime"))
    #expect(message.contains("terminal"))
    #expect(message.contains("sdk"))
}

/// `--job-runtime` (crow#1633) is the per-kind default for scheduled job
/// runs; it rides the same `sdk_runtime_by_kind` object as `--work-runtime`.
@Test func agentsSetParsesTheJobRuntime() throws {
    for runtime in AgentRuntime.allCases {
        let cmd = try AgentsSet.parse(["--job-runtime", runtime.rawValue])
        #expect(cmd.jobRuntime == runtime)
        #expect(cmd.sentParams() == ["sdk_runtime_by_kind": .object(["job": .string(runtime.rawValue)])])
    }
    let both = try AgentsSet.parse(["--work-runtime", "terminal", "--job-runtime", "sdk"])
    #expect(both.sentParams() == [
        "sdk_runtime_by_kind": .object(["work": .string("terminal"), "job": .string("sdk")])
    ])
    let message = setParseMessage(["--job-runtime", "rocket"])
    #expect(message.contains("--job-runtime"))
    #expect(message.contains("terminal"))
}

/// `--review-runtime` (crow#1635) sets the runtime new reviews get, alone or
/// with `--work-runtime` in one `sdk_runtime_by_kind` object.
@Test func agentsSetParsesTheReviewRuntime() throws {
    for runtime in AgentRuntime.allCases {
        let cmd = try AgentsSet.parse(["--review-runtime", runtime.rawValue])
        try cmd.validate()
        #expect(cmd.reviewRuntime == runtime)
        #expect(cmd.sentParams() == [
            "sdk_runtime_by_kind": .object(["review": .string(runtime.rawValue)])
        ])
    }
    let both = try AgentsSet.parse(["--work-runtime", "terminal", "--review-runtime", "sdk"])
    #expect(both.sentParams() == [
        "sdk_runtime_by_kind": .object(["work": .string("terminal"), "review": .string("sdk")])
    ])
    let message = setParseMessage(["--review-runtime", "rocket"])
    #expect(message.contains("--review-runtime"))
    #expect(message.contains("terminal"))
}

/// Every per-kind runtime rides one `sdk_runtime_by_kind` object.
@Test func agentsSetCombinesEveryRuntimeFlag() throws {
    let all = try AgentsSet.parse([
        "--work-runtime", "sdk", "--review-runtime", "sdk", "--job-runtime", "terminal", "--manager-runtime", "sdk",
    ])
    try all.validate()
    #expect(all.sentParams() == [
        "sdk_runtime_by_kind": .object([
            "work": .string("sdk"), "review": .string("sdk"), "job": .string("terminal"), "manager": .string("sdk"),
        ])
    ])
}

/// What ArgumentParser prints for a parse or validation error.
private func setParseMessage(_ args: [String]) -> String {
    do {
        _ = try AgentsSet.parse(args)
        return ""
    } catch {
        return AgentsSet.message(for: error)
    }
}

/// The message a user actually sees on stderr, for asserting we point at the right
/// flag rather than merely throwing something. `parse` runs `validate`, so the
/// rejection surfaces here.
private func setParseError(_ args: [String]) -> String {
    do {
        _ = try AgentsSet.parse(args)
        return ""
    } catch {
        return String(describing: error)
    }
}
