import Foundation
import Testing
import CrowCore
import CrowIPC
@testable import CrowEngine

/// Param decoding and response encoding for the `agents-*` RPC handlers behind
/// `crow agents` (CROW-811).
@Suite("Agents RPC support")
struct AgentsRPCSupportTests {

    /// A registry snapshot, supplied by hand — the whole point of threading
    /// `[KnownAgent]` through instead of reaching for `AgentRegistry.shared`,
    /// which is process-global and seeded by whichever tests ran first.
    private let available: [AgentsRPC.KnownAgent] = [
        .init(kind: .claudeCode, name: "Claude Code", binary: "claude", available: true),
        .init(kind: .codex, name: "OpenAI Codex", binary: "codex", available: true),
    ]

    /// The post-#880 case: a known agent whose binary wasn't on PATH at boot. It
    /// is listed for discoverability but must not be selectable.
    private let withUnavailable: [AgentsRPC.KnownAgent] = [
        .init(kind: .claudeCode, name: "Claude Code", binary: "claude", available: true),
        .init(kind: .codex, name: "OpenAI Codex", binary: "codex", available: true),
        .init(kind: .cursor, name: "Cursor", binary: "cursor-agent", available: false),
    ]

    // MARK: - decodeAgentKind (the registry gate)

    @Test func decodeAgentKindAcceptsARegisteredKind() throws {
        #expect(try AgentsRPC.decodeAgentKind("codex", available: available, label: "x") == .codex)
    }

    /// `AgentKind(rawValue:)` is total, so this gate is the only thing between a
    /// typo and a config that persists unlaunchable sessions.
    @Test func decodeAgentKindRejectsAnUnavailableKindAndNamesTheAlternatives() {
        do {
            _ = try AgentsRPC.decodeAgentKind("clade-code", available: available, label: "x")
            Issue.record("expected a rejection")
        } catch {
            let message = String(describing: error)
            #expect(message.contains("clade-code"))
            #expect(message.contains("claude-code"))
            #expect(message.contains("codex"))
        }
    }

    /// A daemon with nothing registered would otherwise say "Expected one of: ",
    /// which reads like a bug rather than a diagnosis.
    @Test func decodeAgentKindSaysSoWhenNothingIsRegistered() {
        do {
            _ = try AgentsRPC.decodeAgentKind("codex", available: [], label: "x")
            Issue.record("expected a rejection")
        } catch {
            #expect(String(describing: error).contains("no agents are registered"))
        }
    }

    // MARK: - decodeDefaultAgentKind

    /// The PATCH contract: only a genuinely provided value changes anything.
    @Test func decodeDefaultAgentKindReturnsNilForAbsentAndNull() throws {
        #expect(try AgentsRPC.decodeDefaultAgentKind([:], available: available) == nil)
        #expect(
            try AgentsRPC.decodeDefaultAgentKind(
                ["default_agent_kind": .null], available: available) == nil)
    }

    @Test func decodeDefaultAgentKindAcceptsARegisteredKind() throws {
        let params: [String: JSONValue] = ["default_agent_kind": .string("codex")]
        #expect(try AgentsRPC.decodeDefaultAgentKind(params, available: available) == .codex)
    }

    /// A wrong-typed value must throw rather than be treated as absent — the
    /// `params[key]?.stringValue` idiom would report success for a dropped write.
    @Test func decodeDefaultAgentKindRejectsWrongTypes() {
        let bad: [JSONValue] = [.bool(true), .int(1), .double(1.0), .object([:]), .array([])]
        for value in bad {
            #expect(throws: RPCError.self, "expected \(value) to be rejected") {
                _ = try AgentsRPC.decodeDefaultAgentKind(
                    ["default_agent_kind": value], available: available)
            }
        }
    }

    @Test func decodeDefaultAgentKindRejectsAnUnavailableKind() {
        #expect(throws: RPCError.self) {
            _ = try AgentsRPC.decodeDefaultAgentKind(
                ["default_agent_kind": .string("cursor")], available: available)
        }
    }

    // MARK: - decodeByKind

    @Test func decodeByKindReturnsEmptyForAbsentAndNull() throws {
        #expect(try AgentsRPC.decodeByKind([:], available: available).isEmpty)
        #expect(try AgentsRPC.decodeByKind(["by_kind": .null], available: available).isEmpty)
    }

    @Test func decodeByKindAcceptsEveryRole() throws {
        for role in SessionKind.allCases {
            let params: [String: JSONValue] = [
                "by_kind": .object([role.rawValue: .string("codex")])
            ]
            #expect(try AgentsRPC.decodeByKind(params, available: available) == [role: .codex])
        }
    }

    @Test func decodeByKindRejectsANonObject() {
        for value: JSONValue in [.string("codex"), .array([]), .int(1), .bool(true)] {
            #expect(throws: RPCError.self, "expected \(value) to be rejected") {
                _ = try AgentsRPC.decodeByKind(["by_kind": value], available: available)
            }
        }
    }

    @Test func decodeByKindRejectsAnUnknownRoleAndNamesTheValidOnes() {
        do {
            _ = try AgentsRPC.decodeByKind(
                ["by_kind": .object(["deploy": .string("codex")])], available: available)
            Issue.record("expected a rejection")
        } catch {
            let message = String(describing: error)
            #expect(message.contains("deploy"))
            for role in SessionKind.allCases { #expect(message.contains(role.rawValue)) }
        }
    }

    @Test func decodeByKindRejectsANonStringValue() {
        #expect(throws: RPCError.self) {
            _ = try AgentsRPC.decodeByKind(
                ["by_kind": .object(["work": .bool(true)])], available: available)
        }
    }

    @Test func decodeByKindRejectsAnUnavailableKindForARole() {
        #expect(throws: RPCError.self) {
            _ = try AgentsRPC.decodeByKind(
                ["by_kind": .object(["work": .string("cursor")])], available: available)
        }
    }

    // MARK: - Role/agent capability gate (#886 review)

    /// A registry snapshot that includes Antigravity, so the capability gate is
    /// reached rather than short-circuited by the availability gate. Injected as
    /// a value — deliberately not registered in `AgentRegistry.shared`, which is
    /// process-wide and shared with every parallel suite.
    private var availableWithAntigravity: [AgentsRPC.KnownAgent] {
        available + [.init(kind: .antigravity, name: "Antigravity", binary: "agy", available: true)]
    }

    /// Review-on-Antigravity is allowed since #902 wired its review dispatch:
    /// `crow agents set --review antigravity` configures the role, matching
    /// `handoffAgent` (which no longer throws `reviewNotSupported` for the pair).
    @Test func decodeByKindAllowsReviewOnAntigravity() throws {
        #expect(
            try AgentsRPC.decodeByKind(
                ["by_kind": .object(["review": .string("antigravity")])],
                available: availableWithAntigravity)
                == [.review: .antigravity])
    }

    /// The gate is not a role ban: Antigravity now runs every session role,
    /// including `.review` (#902).
    @Test func decodeByKindAllowsAntigravityForEveryRole() throws {
        for role in SessionKind.allCases {
            let params: [String: JSONValue] = [
                "by_kind": .object([role.rawValue: .string("antigravity")])
            ]
            #expect(
                try AgentsRPC.decodeByKind(params, available: availableWithAntigravity)
                    == [role: .antigravity])
        }
    }

    /// …and review itself stays open to every other agent.
    @Test func decodeByKindAllowsReviewCapableAgents() throws {
        for kind in [AgentKind.claudeCode, .codex] {
            let params: [String: JSONValue] = [
                "by_kind": .object(["review": .string(kind.rawValue)])
            ]
            #expect(
                try AgentsRPC.decodeByKind(params, available: availableWithAntigravity)
                    == [.review: kind])
        }
    }

    @Test func validateRoleSupportsAgentMirrorsTheHandoffPredicate() throws {
        // Mirrors `handoffAgent` exactly: it throws iff `shouldRefuseReviewHandoff`
        // does. That predicate refuses nothing today (every agent runs review
        // since #902), so this asserts no throw across the board — and keeps the
        // two surfaces coupled should a future review-incapable agent flip it.
        for role in SessionKind.allCases {
            for kind in [AgentKind.claudeCode, .codex, .cursor, .openCode, .grok, .antigravity, .muse] {
                let refused = SessionService.shouldRefuseReviewHandoff(
                    targetKind: kind, sessionKind: role)
                if refused {
                    #expect(throws: RPCError.self) {
                        try AgentsRPC.validateRoleSupportsAgent(role: role, kind: kind, label: "x")
                    }
                } else {
                    try AgentsRPC.validateRoleSupportsAgent(role: role, kind: kind, label: "x")
                }
            }
        }
    }

    /// The refuse-path actually fires when the predicate says so (#902 review r5,
    /// Green 2). The production predicate is a constant `false`, so the previous
    /// test only ever exercises the no-throw branch — deleting the `throw` in
    /// `validateRoleSupportsAgent` wouldn't fail anything. The injectable `refuses`
    /// seam forces the refused branch, so the coupling breaks *loudly* rather than
    /// on convention alone.
    @Test func validateRoleSupportsAgentThrowsWhenPredicateRefuses() {
        #expect(throws: RPCError.self) {
            try AgentsRPC.validateRoleSupportsAgent(
                role: .review, kind: .antigravity, label: "x",
                refuses: { _, _ in true })
        }
    }

    /// …and stays silent when the predicate allows — the same seam, negative half,
    /// so the guard can't be inverted to "always throw" undetected.
    @Test func validateRoleSupportsAgentIsSilentWhenPredicateAllows() throws {
        try AgentsRPC.validateRoleSupportsAgent(
            role: .review, kind: .antigravity, label: "x",
            refuses: { _, _ in false })
    }

    /// The gate deliberately does NOT fire on `default_agent_kind`. Validating the
    /// *resolved* outcome would make a pre-existing default (settable from web
    /// Settings, which doesn't run this gate) fail every later patch — including
    /// ones touching unrelated roles.
    @Test func defaultAgentKindIsNotSubjectToTheRoleCapabilityGate() throws {
        let params: [String: JSONValue] = ["default_agent_kind": .string("antigravity")]
        #expect(
            try AgentsRPC.decodeDefaultAgentKind(params, available: availableWithAntigravity)
                == .antigravity)
    }

    // MARK: - decodeClear

    @Test func decodeClearReturnsEmptyForAbsentAndNull() throws {
        #expect(try AgentsRPC.decodeClear([:]).isEmpty)
        #expect(try AgentsRPC.decodeClear(["clear": .null]).isEmpty)
    }

    @Test func decodeClearAcceptsEveryRoleAndDedupes() throws {
        let all: JSONValue = .array(SessionKind.allCases.map { .string($0.rawValue) })
        #expect(try AgentsRPC.decodeClear(["clear": all]) == Set(SessionKind.allCases))
        #expect(
            try AgentsRPC.decodeClear(["clear": .array([.string("work"), .string("work")])])
                == [.work])
    }

    @Test func decodeClearRejectsNonArrayAndNonStringEntries() {
        #expect(throws: RPCError.self) { _ = try AgentsRPC.decodeClear(["clear": .string("work")]) }
        #expect(throws: RPCError.self) { _ = try AgentsRPC.decodeClear(["clear": .array([.int(1)])]) }
    }

    @Test func decodeClearRejectsAnUnknownRole() {
        #expect(throws: RPCError.self) {
            _ = try AgentsRPC.decodeClear(["clear": .array([.string("deploy")])])
        }
    }

    // MARK: - validateNoClearConflict

    @Test func validateNoClearConflictRejectsOverlapAndNamesTheRole() {
        do {
            try AgentsRPC.validateNoClearConflict(setting: [.review: .codex], clearing: [.review])
            Issue.record("expected a rejection")
        } catch {
            #expect(String(describing: error).contains("review"))
        }
    }

    @Test func validateNoClearConflictAllowsDisjointRoles() throws {
        try AgentsRPC.validateNoClearConflict(setting: [.work: .codex], clearing: [.review])
    }

    // MARK: - applyByKind

    /// The load-bearing behaviour of the whole ticket. A cleared role's key must be
    /// GONE, not present-and-null: `[String: AgentKind]` cannot decode a JSON null,
    /// and `AppConfig.init(from:)` decodes this map with `try`, so one null value
    /// makes the entire config.json undecodable.
    @Test func applyByKindDeletesClearedRolesRatherThanNullingThem() {
        var stored: [String: AgentKind] = ["work": .codex, "review": .claudeCode]
        AgentsRPC.applyByKind(&stored, setting: [:], clearing: [.review])
        #expect(!stored.keys.contains("review"))
        #expect(stored == ["work": .codex])
    }

    /// PATCH semantics at the pure layer: an unmentioned role keeps its value.
    @Test func applyByKindLeavesUnmentionedRolesAlone() {
        var stored: [String: AgentKind] = ["review": .codex]
        AgentsRPC.applyByKind(&stored, setting: [.work: .claudeCode], clearing: [])
        #expect(stored == ["review": .codex, "work": .claudeCode])
    }

    @Test func applyByKindClearingAnAbsentRoleIsANoOp() {
        var stored: [String: AgentKind] = ["work": .codex]
        AgentsRPC.applyByKind(&stored, setting: [:], clearing: [.manager])
        #expect(stored == ["work": .codex])
    }

    // MARK: - agentsJSON

    @Test func agentsJSONReportsEffectiveResolutionPerRole() {
        var config = AppConfig()
        config.defaultAgentKind = .claudeCode
        config.agentsByKind = ["review": .codex]

        let json = AgentsRPC.agentsJSON(config, available: available).objectValue
        #expect(json?["default_agent_kind"] == .string("claude-code"))
        #expect(json?["by_kind"] == .object(["review": .string("codex")]))
        #expect(json?["effective"] == .object([
            "work": .string("claude-code"),
            "review": .string("codex"),
            "job": .string("claude-code"),
            "manager": .string("claude-code"),
        ]))
        #expect(json?["config_readable"] == .bool(true))
    }

    /// Pins the decision that a `known` row carries no `default` field. The older
    /// `list-agents` has one meaning the *registry* default; here it would sit
    /// beside `default_agent_kind`, the *configured* default, and be misread.
    @Test func agentsJSONKnownEntriesCarryKindNameBinaryAndAvailability() {
        let json = AgentsRPC.agentsJSON(AppConfig(), available: available).objectValue
        let entries = json?["known"]?.arrayValue ?? []
        #expect(entries.count == 2)
        for entry in entries {
            #expect(Set(entry.objectValue?.keys ?? [:].keys)
                == ["kind", "name", "binary", "available"])
        }
        #expect(entries.first?.objectValue?["kind"] == .string("claude-code"))
        #expect(entries.first?.objectValue?["name"] == .string("Claude Code"))
        #expect(entries.first?.objectValue?["binary"] == .string("claude"))
    }

    /// #879/#880's surface-but-disable contract, mirrored on the CLI: an off-PATH
    /// agent is *listed* (so it reads as "not installed" rather than vanishing)
    /// but flagged unavailable.
    @Test func agentsJSONListsKnownButUnavailableAgents() {
        let json = AgentsRPC.agentsJSON(AppConfig(), available: withUnavailable).objectValue
        let entries = json?["known"]?.arrayValue ?? []
        #expect(entries.count == 3)
        let cursor = entries.first { $0.objectValue?["kind"] == .string("cursor") }
        #expect(cursor?.objectValue?["available"] == .bool(false))
        #expect(cursor?.objectValue?["binary"] == .string("cursor-agent"))
    }

    /// …and listing it must not make it selectable — the launch gate is the
    /// per-row flag, matching the registry, which never enters an unavailable
    /// agent into its launchable map.
    @Test func aKnownButUnavailableAgentIsNotSelectable() {
        for params: [String: JSONValue] in [
            ["default_agent_kind": .string("cursor")],
            ["by_kind": .object(["work": .string("cursor")])],
        ] {
            #expect(throws: RPCError.self, "cursor is listed but not installed") {
                _ = try AgentsRPC.decodeDefaultAgentKind(params, available: withUnavailable)
                _ = try AgentsRPC.decodeByKind(params, available: withUnavailable)
            }
        }
    }

    /// The rejection names the binary and the fix rather than "expected one of",
    /// which would be actively confusing when the agent IS in `crow agents list`.
    @Test func theNotInstalledRejectionNamesTheBinary() {
        do {
            _ = try AgentsRPC.decodeAgentKind("cursor", available: withUnavailable, label: "x")
            Issue.record("expected a rejection")
        } catch {
            let message = String(describing: error)
            #expect(message.contains("known but not installed"))
            #expect(message.contains("cursor-agent"))  // the PATH token
            #expect(!message.contains("Expected one of"))
        }
    }

    /// A hand-edited key that isn't a real role decodes fine (the map's keys are
    /// unvalidated Strings) and the resolver ignores it. Echoing it in `by_kind`
    /// while omitting it from `effective` is what makes that drift visible.
    @Test func agentsJSONEchoesAnUnknownStoredRoleButOmitsItFromEffective() {
        var config = AppConfig()
        config.agentsByKind = ["deploy": .codex]

        let json = AgentsRPC.agentsJSON(config, available: available).objectValue
        #expect(json?["by_kind"] == .object(["deploy": .string("codex")]))
        #expect(json?["effective"]?.objectValue?["deploy"] == nil)
        #expect(json?["effective"]?.objectValue?.count == SessionKind.allCases.count)
    }

    @Test func agentsJSONReportsConfigUnreadable() {
        let json = AgentsRPC.agentsJSON(
            AppConfig(), available: available, configReadable: false
        ).objectValue
        #expect(json?["config_readable"] == .bool(false))
    }

    // MARK: - SDK runtime (#1614)

    @Test func agentsJSONReportsTheSDKRuntimeBlockOffByDefault() {
        let json = AgentsRPC.agentsJSON(AppConfig(), available: available).objectValue
        #expect(json?["sdk_runtime"] == .object([
            "enabled": .bool(false),
            "by_kind": .object([:]),
            "effective": .object([
                "work": .string("terminal"),
                "review": .string("terminal"),
                "job": .string("terminal"),
                "manager": .string("terminal"),
            ]),
            "continue_after_restart": .bool(true),
            "prompt_suggestions": .bool(true),
            "opencode_jobs_without_asking": .bool(false),
            "opencode_managers_without_asking": .bool(false),
        ]))
    }

    /// `effective` is `terminal` for every kind while the flag is off, whatever is
    /// stored; once on, `work`, `review` (crow#1635), `job` (crow#1633) and
    /// `manager` (crow#1634) follow `by_kind`, and a kind it doesn't name is
    /// `terminal`.
    @Test func agentsJSONSDKRuntimeEffectiveFollowsTheFlag() {
        var config = AppConfig()
        config.sdkRuntime = SDKRuntimeSettings(
            enabled: false, byKind: ["work": .sdk, "review": .sdk, "job": .sdk, "manager": .sdk])
        var block = AgentsRPC.agentsJSON(config, available: available).objectValue?["sdk_runtime"]?.objectValue
        #expect(block?["enabled"] == .bool(false))
        #expect(block?["by_kind"] == .object([
            "work": .string("sdk"), "review": .string("sdk"), "job": .string("sdk"), "manager": .string("sdk"),
        ]))
        #expect(block?["effective"]?.objectValue?["work"] == .string("terminal"))
        #expect(block?["effective"]?.objectValue?["review"] == .string("terminal"))

        config.sdkRuntime.enabled = true
        block = AgentsRPC.agentsJSON(config, available: available).objectValue?["sdk_runtime"]?.objectValue
        #expect(block?["enabled"] == .bool(true))
        #expect(block?["effective"] == .object([
            "work": .string("sdk"),
            "review": .string("sdk"),
            "job": .string("sdk"),
            "manager": .string("sdk"),
        ]))

        config.sdkRuntime.byKind = ["work": .sdk]
        block = AgentsRPC.agentsJSON(config, available: available).objectValue?["sdk_runtime"]?.objectValue
        #expect(block?["effective"]?.objectValue?["manager"] == .string("terminal"))
        #expect(block?["effective"]?.objectValue?["review"] == .string("terminal"))
    }

    /// The agent block's own `effective` is untouched by the new block, so
    /// `warnAboutStrandedRoles` keeps reading agent kinds only.
    @Test func agentsJSONKeepsTheAgentEffectiveSeparate() {
        var config = AppConfig()
        config.sdkRuntime = SDKRuntimeSettings(enabled: true, byKind: ["work": .sdk])
        let json = AgentsRPC.agentsJSON(config, available: available).objectValue
        #expect(json?["effective"]?.objectValue?["work"] == .string("claude-code"))
    }

    // MARK: - Continue after restart (#1625)

    @Test func agentsJSONReportsContinueAfterRestart() {
        var config = AppConfig()
        config.sdkRuntime.continueAfterRestart = false
        let block = AgentsRPC.agentsJSON(config, available: available).objectValue?["sdk_runtime"]?.objectValue
        #expect(block?["continue_after_restart"] == .bool(false))
    }

    @Test func decodeSDKContinueAfterRestart() throws {
        #expect(try AgentsRPC.decodeSDKContinueAfterRestart([:]) == nil)
        #expect(try AgentsRPC.decodeSDKContinueAfterRestart(["sdk_continue_after_restart": .null]) == nil)
        #expect(try AgentsRPC.decodeSDKContinueAfterRestart(["sdk_continue_after_restart": .bool(false)]) == false)
        #expect(try AgentsRPC.decodeSDKContinueAfterRestart(["sdk_continue_after_restart": .bool(true)]) == true)
        for value: JSONValue in [.string("true"), .int(0), .object([:])] {
            #expect(throws: RPCError.self, "\(value)") {
                _ = try AgentsRPC.decodeSDKContinueAfterRestart(["sdk_continue_after_restart": value])
            }
        }
    }

    /// Only what was passed changes: the setting alone leaves the flag and
    /// `byKind` as they were, and nil leaves the setting.
    @Test func applySDKRuntimePatchesContinueAfterRestart() {
        var stored = SDKRuntimeSettings(enabled: true, byKind: ["work": .sdk])
        AgentsRPC.applySDKRuntime(&stored, enabled: nil, byKind: [:], continueAfterRestart: false)
        #expect(stored == SDKRuntimeSettings(enabled: true, byKind: ["work": .sdk], continueAfterRestart: false))
        AgentsRPC.applySDKRuntime(&stored, enabled: false, byKind: [:])
        #expect(stored.continueAfterRestart == false)
        #expect(stored.enabled == false)
    }

    // MARK: - Prompt suggestions (#1734)

    @Test func agentsJSONReportsPromptSuggestions() {
        var config = AppConfig()
        config.sdkRuntime.promptSuggestions = false
        let block = AgentsRPC.agentsJSON(config, available: available).objectValue?["sdk_runtime"]?.objectValue
        #expect(block?["prompt_suggestions"] == .bool(false))
        #expect(block?["continue_after_restart"] == .bool(true))
    }

    @Test func decodeSDKPromptSuggestions() throws {
        #expect(try AgentsRPC.decodeSDKPromptSuggestions([:]) == nil)
        #expect(try AgentsRPC.decodeSDKPromptSuggestions(["sdk_prompt_suggestions": .null]) == nil)
        #expect(try AgentsRPC.decodeSDKPromptSuggestions(["sdk_prompt_suggestions": .bool(false)]) == false)
        #expect(try AgentsRPC.decodeSDKPromptSuggestions(["sdk_prompt_suggestions": .bool(true)]) == true)
        for value: JSONValue in [.string("true"), .int(0), .object([:])] {
            #expect(throws: RPCError.self, "\(value)") {
                _ = try AgentsRPC.decodeSDKPromptSuggestions(["sdk_prompt_suggestions": value])
            }
        }
    }

    /// Only what was passed changes: the setting alone leaves the flag,
    /// `byKind` and `continueAfterRestart` as they were, and nil leaves the
    /// setting.
    @Test func applySDKRuntimePatchesPromptSuggestions() {
        var stored = SDKRuntimeSettings(enabled: true, byKind: ["work": .sdk])
        AgentsRPC.applySDKRuntime(&stored, enabled: nil, byKind: [:], promptSuggestions: false)
        #expect(stored == SDKRuntimeSettings(enabled: true, byKind: ["work": .sdk], promptSuggestions: false))
        AgentsRPC.applySDKRuntime(&stored, enabled: false, byKind: [:], continueAfterRestart: false)
        #expect(stored.promptSuggestions == false)
        #expect(stored.continueAfterRestart == false)
        #expect(stored.enabled == false)
    }

    // MARK: - OpenCode without asking (crow#2039)

    /// Each setting is decoded, stored and reported apart from the other, and
    /// anything but a Bool is refused.
    @Test func openCodeWithoutAskingIsTwoSettings() throws {
        let decoders: [(String, ([String: JSONValue]) throws -> Bool?)] = [
            ("opencode_jobs_without_asking", AgentsRPC.decodeOpenCodeJobsWithoutAsking),
            ("opencode_managers_without_asking", AgentsRPC.decodeOpenCodeManagersWithoutAsking),
        ]
        for (key, decode) in decoders {
            #expect(try decode([:]) == nil)
            #expect(try decode([key: .null]) == nil)
            #expect(try decode([key: .bool(true)]) == true)
            for value: JSONValue in [.string("true"), .int(1), .object([:])] {
                let error = #expect(throws: RPCError.self) { _ = try decode([key: value]) }
                #expect(error.map { "\($0)" }?.contains(key) == true)
            }
        }
        var config = AppConfig()
        AgentsRPC.applySDKRuntime(&config.sdkRuntime, enabled: nil, byKind: [:], openCodeJobsWithoutAsking: true)
        #expect(config.sdkRuntime == SDKRuntimeSettings(openCodeJobsWithoutAsking: true))
        AgentsRPC.applySDKRuntime(&config.sdkRuntime, enabled: true, byKind: [:], openCodeManagersWithoutAsking: true)
        #expect(config.sdkRuntime == SDKRuntimeSettings(
            enabled: true, openCodeJobsWithoutAsking: true, openCodeManagersWithoutAsking: true))
        AgentsRPC.applySDKRuntime(&config.sdkRuntime, enabled: nil, byKind: [:], openCodeJobsWithoutAsking: false)
        let block = AgentsRPC.agentsJSON(config, available: available).objectValue?["sdk_runtime"]?.objectValue
        #expect(block?["opencode_jobs_without_asking"] == .bool(false))
        #expect(block?["opencode_managers_without_asking"] == .bool(true))
    }

    @Test func decodeSDKRuntimeEnabledReturnsNilForAbsentAndNull() throws {
        #expect(try AgentsRPC.decodeSDKRuntimeEnabled([:]) == nil)
        #expect(try AgentsRPC.decodeSDKRuntimeEnabled(["sdk_runtime_enabled": .null]) == nil)
    }

    @Test func decodeSDKRuntimeEnabledAcceptsBooleans() throws {
        #expect(try AgentsRPC.decodeSDKRuntimeEnabled(["sdk_runtime_enabled": .bool(true)]) == true)
        #expect(try AgentsRPC.decodeSDKRuntimeEnabled(["sdk_runtime_enabled": .bool(false)]) == false)
    }

    /// A string `"true"` is not coerced: a wrong-typed value is an error, not a
    /// silent "leave unchanged".
    @Test func decodeSDKRuntimeEnabledRejectsWrongTypes() {
        for value: JSONValue in [.string("true"), .string("maybe"), .int(1), .array([])] {
            #expect(throws: RPCError.self, "\(value)") {
                _ = try AgentsRPC.decodeSDKRuntimeEnabled(["sdk_runtime_enabled": value])
            }
        }
    }

    @Test func decodeSDKRuntimeByKindReturnsEmptyForAbsentAndNull() throws {
        #expect(try AgentsRPC.decodeSDKRuntimeByKind([:]).isEmpty)
        #expect(try AgentsRPC.decodeSDKRuntimeByKind(["sdk_runtime_by_kind": .null]).isEmpty)
    }

    @Test func decodeSDKRuntimeByKindAcceptsWorkAndManagerForBothRuntimes() throws {
        for runtime in AgentRuntime.allCases {
            let decoded = try AgentsRPC.decodeSDKRuntimeByKind(
                ["sdk_runtime_by_kind": .object(["work": .string(runtime.rawValue), "manager": .string(runtime.rawValue)])])
            #expect(decoded == [.work: runtime, .manager: runtime])
        }
    }

    /// Scheduled jobs run on the SDK too (#1633): `--job-runtime`.
    @Test func decodeSDKRuntimeByKindAcceptsJobForBothRuntimes() throws {
        for runtime in AgentRuntime.allCases {
            let decoded = try AgentsRPC.decodeSDKRuntimeByKind(
                ["sdk_runtime_by_kind": .object(["job": .string(runtime.rawValue), "work": .string("sdk")])])
            #expect(decoded == [.job: runtime, .work: .sdk])
        }
    }

    /// Reviews run on the SDK too (#1635).
    @Test func decodeSDKRuntimeByKindAcceptsReviewForBothRuntimes() throws {
        for runtime in AgentRuntime.allCases {
            let decoded = try AgentsRPC.decodeSDKRuntimeByKind(
                ["sdk_runtime_by_kind": .object(["review": .string(runtime.rawValue)])])
            #expect(decoded == [.review: runtime])
        }
    }

    /// Every session role runs on the SDK in this release: work (#1622),
    /// jobs (#1633), Managers (crow#1634) and reviews (#1635). Only a name
    /// that isn't a role is refused, and it says so.
    @Test func decodeSDKRuntimeByKindAcceptsEveryRole() throws {
        #expect(SDKRuntimeSettings.supportedKinds == Set(SessionKind.allCases))
        let all = Dictionary(uniqueKeysWithValues: SessionKind.allCases.map { ($0.rawValue, JSONValue.string("sdk")) })
        let decoded = try AgentsRPC.decodeSDKRuntimeByKind(["sdk_runtime_by_kind": .object(all)])
        #expect(decoded == Dictionary(uniqueKeysWithValues: SessionKind.allCases.map { ($0, AgentRuntime.sdk) }))
        do {
            _ = try AgentsRPC.decodeSDKRuntimeByKind(["sdk_runtime_by_kind": .object(["deploy": .string("sdk")])])
            Issue.record("deploy should be rejected")
        } catch {
            #expect(String(describing: error).contains("is not a session role (sdk_runtime_by_kind)"))
        }
    }

    @Test func decodeSDKRuntimeByKindRejectsBadShapesAndValues() {
        let cases: [(String, JSONValue)] = [
            ("non-object", .string("sdk")),
            ("unknown role", .object(["deploy": .string("sdk")])),
            ("non-string runtime", .object(["work": .bool(true)])),
            ("unknown runtime", .object(["work": .string("rocket")])),
            ("wrong-case runtime", .object(["work": .string("SDK")])),
        ]
        for (label, value) in cases {
            #expect(throws: RPCError.self, "\(label)") {
                _ = try AgentsRPC.decodeSDKRuntimeByKind(["sdk_runtime_by_kind": value])
            }
        }
    }

    @Test func theUnknownRuntimeRejectionNamesTheValidOnes() {
        do {
            _ = try AgentsRPC.decodeSDKRuntimeByKind(
                ["sdk_runtime_by_kind": .object(["work": .string("rocket")])])
            Issue.record("expected a rejection")
        } catch {
            let message = String(describing: error)
            #expect(message.contains("rocket"))
            #expect(message.contains("terminal, sdk"))
        }
    }

    @Test func applySDKRuntimePatchesOnlyWhatWasGiven() {
        var stored = SDKRuntimeSettings(enabled: false, byKind: ["work": .sdk])
        AgentsRPC.applySDKRuntime(&stored, enabled: true, byKind: [:])
        #expect(stored == SDKRuntimeSettings(enabled: true, byKind: ["work": .sdk]))

        AgentsRPC.applySDKRuntime(&stored, enabled: nil, byKind: [.work: .terminal])
        #expect(stored == SDKRuntimeSettings(enabled: true, byKind: ["work": .terminal]))

        AgentsRPC.applySDKRuntime(&stored, enabled: false, byKind: [:])
        #expect(stored.enabled == false)
        #expect(stored.byKind == ["work": .terminal], "turning the flag off keeps the stored choice")
    }

    @Test func agentsJSONHandlesAnEmptyRegistry() {
        let json = AgentsRPC.agentsJSON(AppConfig(), available: []).objectValue
        #expect(json?["known"] == .array([]))
        // Resolution is still reported: the config says what it says regardless of
        // what this daemon happens to have found on PATH.
        #expect(json?["effective"]?.objectValue?.count == SessionKind.allCases.count)
    }
}
