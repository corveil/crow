import Foundation
import Testing
@testable import CrowCore

// MARK: - Session Model

@Test func sessionDefaultValues() {
    let session = Session(name: "test")
    #expect(session.status == .active)
    #expect(session.ticketURL == nil)
    #expect(session.ticketTitle == nil)
    #expect(session.ticketNumber == nil)
    #expect(session.provider == nil)
    #expect(session.codeProvider == nil)
    #expect(session.createdAt <= Date())
    #expect(session.updatedAt <= Date())
}

@Test func sessionCodableRoundTrip() throws {
    let session = Session(
        name: "full-session",
        status: .inReview,
        ticketURL: "https://github.com/org/repo/issues/42",
        ticketTitle: "Fix the thing",
        ticketNumber: 42,
        provider: .github,
        codeProvider: .gitlab
    )
    let data = try JSONEncoder().encode(session)
    let decoded = try JSONDecoder().decode(Session.self, from: data)

    #expect(decoded.id == session.id)
    #expect(decoded.name == "full-session")
    #expect(decoded.status == .inReview)
    #expect(decoded.ticketURL == "https://github.com/org/repo/issues/42")
    #expect(decoded.ticketTitle == "Fix the thing")
    #expect(decoded.ticketNumber == 42)
    #expect(decoded.provider == .github)
    #expect(decoded.codeProvider == .gitlab)
}

@Test func sessionCodableWithNilOptionals() throws {
    let session = Session(name: "minimal")
    let data = try JSONEncoder().encode(session)
    let decoded = try JSONDecoder().decode(Session.self, from: data)

    #expect(decoded.name == "minimal")
    #expect(decoded.ticketURL == nil)
    #expect(decoded.ticketTitle == nil)
    #expect(decoded.ticketNumber == nil)
    #expect(decoded.provider == nil)
    #expect(decoded.codeProvider == nil)
}

@Test func sessionBackwardCompatDecodingWithoutCodeProvider() throws {
    // Persisted state.json predating CROW-414 has no `codeProvider`. Decode
    // must succeed and default the field to nil so the runtime fallback
    // (`session.codeProvider ?? session.provider`) routes legacy sessions
    // to the same backend they used pre-split.
    let id = UUID()
    let date = Date()
    let formatter = ISO8601DateFormatter()
    formatter.formatOptions = [.withInternetDateTime]
    let dateStr = formatter.string(from: date)
    let json: [String: Any] = [
        "id": id.uuidString,
        "name": "legacy",
        "status": "active",
        "kind": "work",
        "provider": "github",
        "createdAt": dateStr,
        "updatedAt": dateStr,
    ]
    let data = try JSONSerialization.data(withJSONObject: json)
    let decoder = JSONDecoder()
    decoder.dateDecodingStrategy = .iso8601
    let session = try decoder.decode(Session.self, from: data)
    #expect(session.provider == .github)
    #expect(session.codeProvider == nil)
}

@Test func sessionBackwardCompatDecodingLastReviewedHeadSha() throws {
    // Persisted state.json predating CROW-290 has no `lastReviewedHeadSha`.
    // Decode must succeed and default the field to nil.
    let id = UUID()
    let date = Date()
    let formatter = ISO8601DateFormatter()
    formatter.formatOptions = [.withInternetDateTime]
    let dateStr = formatter.string(from: date)
    let json: [String: Any] = [
        "id": id.uuidString,
        "name": "legacy",
        "status": "active",
        "kind": "review",
        "createdAt": dateStr,
        "updatedAt": dateStr,
    ]
    let data = try JSONSerialization.data(withJSONObject: json)
    let decoder = JSONDecoder()
    decoder.dateDecodingStrategy = .iso8601
    let session = try decoder.decode(Session.self, from: data)
    #expect(session.lastReviewedHeadSha == nil)
    #expect(session.kind == .review)
}

@Test func sessionRoundTripsLastReviewedHeadSha() throws {
    let session = Session(
        name: "review",
        kind: .review,
        lastReviewedHeadSha: "deadbeef"
    )
    let data = try JSONEncoder().encode(session)
    let decoded = try JSONDecoder().decode(Session.self, from: data)
    #expect(decoded.lastReviewedHeadSha == "deadbeef")
}

@Test func sessionBackwardCompatDecodingLocked() throws {
    // Persisted state.json predating CROW-569 has neither `locked` nor the
    // legacy `pinned` key. Decode must succeed and default to false so legacy
    // sessions remain eligible for normal auto-cleanup.
    let id = UUID()
    let date = Date()
    let formatter = ISO8601DateFormatter()
    formatter.formatOptions = [.withInternetDateTime]
    let dateStr = formatter.string(from: date)
    let json: [String: Any] = [
        "id": id.uuidString,
        "name": "legacy",
        "status": "completed",
        "kind": "job",
        "createdAt": dateStr,
        "updatedAt": dateStr,
    ]
    let data = try JSONSerialization.data(withJSONObject: json)
    let decoder = JSONDecoder()
    decoder.dateDecodingStrategy = .iso8601
    let session = try decoder.decode(Session.self, from: data)
    #expect(session.locked == false)
}

@Test func sessionMCPWritesBlockedDefaultsFalseAndRoundTrips() throws {
    // CROW-1562: sessions persisted before the MCP opt-out decode unblocked,
    // and a blocked session stays blocked across a save.
    let json = #"{"id":"6B1C1F6E-1C2B-4E54-9C61-0D7A0E4F1A11","name":"old","status":"active","createdAt":0,"updatedAt":0}"#
    let legacy = try JSONDecoder().decode(Session.self, from: Data(json.utf8))
    #expect(legacy.mcpWritesBlocked == false)
    #expect(legacy.locked == false)

    var blocked = Session(name: "blocked")
    blocked.mcpWritesBlocked = true
    let decoded = try JSONDecoder().decode(Session.self, from: JSONEncoder().encode(blocked))
    #expect(decoded.mcpWritesBlocked)
    #expect(decoded.locked == false, "the opt-out is not the retention lock")
}

@Test func sessionDecodesLegacyPinnedKeyAsLocked() throws {
    // A session locked under CROW-569 was persisted with the `pinned` key.
    // After the CROW-573 rename it must still decode as locked so users don't
    // silently lose the protection on upgrade.
    let id = UUID()
    let date = Date()
    let formatter = ISO8601DateFormatter()
    formatter.formatOptions = [.withInternetDateTime]
    let dateStr = formatter.string(from: date)
    let json: [String: Any] = [
        "id": id.uuidString,
        "name": "legacy-pinned",
        "status": "completed",
        "kind": "job",
        "createdAt": dateStr,
        "updatedAt": dateStr,
        "pinned": true,
    ]
    let data = try JSONSerialization.data(withJSONObject: json)
    let decoder = JSONDecoder()
    decoder.dateDecodingStrategy = .iso8601
    let session = try decoder.decode(Session.self, from: data)
    #expect(session.locked == true)
}

@Test func sessionRoundTripsLocked() throws {
    let session = Session(name: "locked-job", kind: .job, locked: true)
    let data = try JSONEncoder().encode(session)
    let decoded = try JSONDecoder().decode(Session.self, from: data)
    #expect(decoded.locked == true)
}

@Test func sessionBackwardCompatDecodingWithoutAlignmentFields() throws {
    // Persisted state.json predating #696 has neither `orgGoal` nor
    // `ticketPriority`. Decode must succeed with nils, and the derived
    // alignment weight must be exactly neutral — the no-regression guarantee.
    let id = UUID()
    let date = Date()
    let formatter = ISO8601DateFormatter()
    formatter.formatOptions = [.withInternetDateTime]
    let dateStr = formatter.string(from: date)
    let json: [String: Any] = [
        "id": id.uuidString,
        "name": "legacy",
        "status": "active",
        "kind": "work",
        "createdAt": dateStr,
        "updatedAt": dateStr,
    ]
    let data = try JSONSerialization.data(withJSONObject: json)
    let decoder = JSONDecoder()
    decoder.dateDecodingStrategy = .iso8601
    let session = try decoder.decode(Session.self, from: data)
    #expect(session.orgGoal == nil)
    #expect(session.ticketPriority == nil)
    #expect(session.alignmentWeight == AlignmentWeight.neutral)
}

@Test func sessionRoundTripsOrgGoalAndTicketPriority() throws {
    let session = Session(
        name: "aligned",
        orgGoal: "Q3 latency KPI",
        ticketPriority: .high
    )
    let data = try JSONEncoder().encode(session)
    let decoded = try JSONDecoder().decode(Session.self, from: data)
    #expect(decoded.orgGoal == "Q3 latency KPI")
    #expect(decoded.ticketPriority == .high)
    #expect(decoded.alignmentWeight
        == AlignmentWeight.weight(priority: .high, hasOrgGoal: true))
}

@Test func sessionManagerKindRoundTrip() throws {
    let session = Session(name: "Manager 2", kind: .manager)
    #expect(session.isManager)
    let data = try JSONEncoder().encode(session)
    let decoded = try JSONDecoder().decode(Session.self, from: data)
    #expect(decoded.kind == .manager)
    #expect(decoded.isManager)
    #expect(decoded.harnessConversationID == nil)
}

@Test func sessionHarnessConversationIDRoundTrip() throws {
    var session = Session(name: "Manager 2", kind: .manager)
    let recorded = session.recordHarnessConversationID("claude-ses-1")
    #expect(recorded)
    #expect(session.harnessConversationID == "claude-ses-1")
    // Crow's own UUID is the hook --session, not a harness id.
    let rejected = session.recordHarnessConversationID(session.id.uuidString)
    #expect(!rejected)
    #expect(session.harnessConversationID == "claude-ses-1")
    let data = try JSONEncoder().encode(session)
    let decoded = try JSONDecoder().decode(Session.self, from: data)
    #expect(decoded.harnessConversationID == "claude-ses-1")
}

@Test func applyAgentKindClearsHarnessConversationID() {
    var session = Session(name: "Manager", kind: .manager, agentKind: .claudeCode)
    _ = session.recordHarnessConversationID("claude-ses-1")
    let unchanged = session.applyAgentKind(.claudeCode)
    #expect(!unchanged)
    #expect(session.harnessConversationID == "claude-ses-1")
    let swapped = session.applyAgentKind(.cursor)
    #expect(swapped)
    #expect(session.agentKind == .cursor)
    #expect(session.harnessConversationID == nil)
}

/// crow#1872 review: a model and effort belong to the agent they were chosen
/// for. A handoff leaves them stored but out of use, and choosing again under
/// the new agent drops them, so one never reaches the other harness.
@Test func agentOptionsFollowTheAgentTheyWereChosenFor() throws {
    var session = Session(name: "c", kind: .work, agentKind: .codex, agentRuntime: .sdk)
    session.chooseAgentOptions(model: "gpt-5.5", effort: "minimal")
    #expect(session.agentOptionsAgentKind == .codex)
    #expect(session.currentAgentModel == "gpt-5.5" && session.currentAgentEffort == "minimal")

    // Kept across a store round trip.
    let decoded = try JSONDecoder().decode(Session.self, from: JSONEncoder().encode(session))
    #expect(decoded.agentOptionsAgentKind == .codex && decoded.currentAgentModel == "gpt-5.5")

    // Handed to Claude Code: still stored, no longer used.
    session.applyAgentKind(.claudeCode)
    #expect(!session.agentOptionsAreCurrent)
    #expect(session.currentAgentModel == nil && session.currentAgentEffort == nil)
    #expect(session.agentModel == "gpt-5.5")

    // An effort chosen for Claude Code drops Codex's model rather than revive it.
    session.chooseAgentOptions(model: nil, effort: "high")
    #expect(session.agentOptionsAgentKind == .claudeCode)
    #expect(session.currentAgentModel == nil && session.currentAgentEffort == "high")
    #expect(session.agentModel == nil)
    // Empty goes back to the default; nil leaves a value as it is.
    session.chooseAgentOptions(model: "opus", effort: nil)
    session.chooseAgentOptions(model: nil, effort: "")
    #expect(session.currentAgentModel == "opus" && session.currentAgentEffort == nil)

    // Back to Codex: Claude Code's choice stays behind too.
    session.applyAgentKind(.codex)
    #expect(session.currentAgentModel == nil)
}

/// Options stored before crow#1872 recorded no agent: they were Claude
/// Code's, the only agent the SDK ran, so they don't apply to a session that
/// runs Codex now.
@Test func untaggedAgentOptionsAreClaudeCodes() {
    var claude = Session(name: "w", agentKind: .claudeCode, agentModel: "opus", agentEffort: "high")
    #expect(claude.agentOptionsAgentKind == nil)
    #expect(claude.currentAgentModel == "opus" && claude.currentAgentEffort == "high")
    claude.applyAgentKind(.codex)
    #expect(claude.currentAgentModel == nil && claude.currentAgentEffort == nil)
}

/// crow#1875 review round 6: a Claude runner that outlived the primary
/// Manager's change to Codex reports its Claude id. It isn't the session's
/// to resume, so it isn't recorded; the Codex runner's is.
@Test func aRunnersConversationIsRecordedOnlyForTheAgentTheSessionRuns() {
    var session = Session(name: "Manager", kind: .manager, agentKind: .claudeCode)
    #expect(session.sdkHarness == .claude)
    let claudeRecorded = session.recordHarnessConversationID("claude-1", from: .claude)
    #expect(claudeRecorded)
    session.applyAgentKind(.codex)
    #expect(session.sdkHarness == .codex)
    #expect(session.harnessConversationID == nil)
    let staleRecorded = session.recordHarnessConversationID("claude-2", from: .claude)
    #expect(!staleRecorded)
    #expect(session.harnessConversationID == nil)
    let codexRecorded = session.recordHarnessConversationID("thread-1", from: .codex)
    #expect(codexRecorded)
    #expect(session.harnessConversationID == "thread-1")
    // An agent the SDK runtime doesn't run records no runner's id.
    session.applyAgentKind(.cursor)
    #expect(session.sdkHarness == nil)
    let cursorRecorded = session.recordHarnessConversationID("thread-2", from: .codex)
    #expect(!cursorRecorded)
}

/// crow#1875 review round 7: what a hook may record. On a terminal, a hook
/// sets the conversation (CROW-1281); on the SDK runtime only the runner's
/// `session.started` does, and a hook refreshes it.
@Test func aHookSetsATerminalSessionsConversationAndOnlyRefreshesAnSDKSessions() {
    var terminal = Session(name: "w", agentKind: .claudeCode)
    let set = terminal.recordHookConversationID("claude-1")
    #expect(set && terminal.harnessConversationID == "claude-1")
    let otherAgent = terminal.recordHookConversationID("thread-1", agent: .codex)
    #expect(!otherAgent && terminal.harnessConversationID == "claude-1")

    var sdk = Session(name: "Manager", kind: .manager, agentKind: .codex, agentRuntime: .sdk)
    let unset = sdk.recordHookConversationID("claude-2")
    #expect(!unset && sdk.harnessConversationID == nil)
    let t0 = Date(timeIntervalSince1970: 1_800_000_000)
    _ = sdk.recordHarnessConversationID("thread-1", from: .codex, at: t0)
    let replaced = sdk.recordHookConversationID("claude-2")
    #expect(!replaced && sdk.harnessConversationID == "thread-1")
    let refreshed = sdk.recordHookConversationID("thread-1", agent: .codex, at: t0.addingTimeInterval(600))
    #expect(refreshed, "its activity is stamped")
    #expect(sdk.harnessConversationHistory.last?.lastActiveAt == t0.addingTimeInterval(600))
}

@Test func sessionHarnessConversationIDDefaultsNilOnLegacyJSON() throws {
    let id = UUID()
    let date = Date()
    let formatter = ISO8601DateFormatter()
    formatter.formatOptions = [.withInternetDateTime]
    let json: [String: Any] = [
        "id": id.uuidString,
        "name": "legacy-manager",
        "status": "active",
        "kind": "manager",
        "createdAt": formatter.string(from: date),
        "updatedAt": formatter.string(from: date),
    ]
    let data = try JSONSerialization.data(withJSONObject: json)
    let decoder = JSONDecoder()
    decoder.dateDecodingStrategy = .iso8601
    let session = try decoder.decode(Session.self, from: data)
    #expect(session.harnessConversationID == nil)
}

@Test func sessionWorkKindIsNotManager() {
    #expect(Session(name: "work").isManager == false)
    #expect(Session(name: "review", kind: .review).isManager == false)
}

@Test func sessionDefaultsIsExploreFalse() {
    #expect(Session(name: "work").isExplore == false)
}

@Test func sessionRoundTripsIsExplore() throws {
    let session = Session(name: "explore-ticket", isExplore: true)
    let data = try JSONEncoder().encode(session)
    let decoded = try JSONDecoder().decode(Session.self, from: data)
    #expect(decoded.isExplore == true)
}

/// An epic's cascade session is marked as one, and a session stored before the
/// mark existed isn't.
@Test func sessionRoundTripsIsCascade() throws {
    let data = try JSONEncoder().encode(Session(name: "crow-1802-cascade-x", isCascade: true))
    #expect(try JSONDecoder().decode(Session.self, from: data).isCascade)
    var old = try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])
    #expect(old.removeValue(forKey: "isCascade") != nil)
    let decoded = try JSONDecoder().decode(Session.self, from: JSONSerialization.data(withJSONObject: old))
    #expect(!decoded.isCascade)
}

@Test func sessionBackwardCompatDecodingWithoutIsExplore() throws {
    // Persisted state.json predating CROW-1149 has no `isExplore`. Decode
    // must succeed and default to false so legacy work sessions stay builds.
    let id = UUID()
    let date = Date()
    let formatter = ISO8601DateFormatter()
    formatter.formatOptions = [.withInternetDateTime]
    let dateStr = formatter.string(from: date)
    let json: [String: Any] = [
        "id": id.uuidString,
        "name": "legacy",
        "status": "active",
        "kind": "work",
        "createdAt": dateStr,
        "updatedAt": dateStr,
    ]
    let data = try JSONSerialization.data(withJSONObject: json)
    let decoder = JSONDecoder()
    decoder.dateDecodingStrategy = .iso8601
    let session = try decoder.decode(Session.self, from: data)
    #expect(session.isExplore == false)
}

// MARK: - Agent runtime (#1614)

@Test func sessionDefaultsAgentRuntimeToTerminal() {
    #expect(Session(name: "work").agentRuntime == .terminal)
}

@Test func sessionRoundTripsAgentRuntime() throws {
    let session = Session(name: "sdk-one", agentRuntime: .sdk)
    let data = try JSONEncoder().encode(session)
    let object = try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])
    #expect(object["agentRuntime"] as? String == "sdk")
    let decoded = try JSONDecoder().decode(Session.self, from: data)
    #expect(decoded.agentRuntime == .sdk)
}

/// A `sessions.json` written before the field existed loads every session as a
/// terminal session, and a value from a newer build loads as one too.
@Test func sessionDecodesMissingOrUnknownAgentRuntimeAsTerminal() throws {
    let formatter = ISO8601DateFormatter()
    formatter.formatOptions = [.withInternetDateTime]
    let dateStr = formatter.string(from: Date())
    let decoder = JSONDecoder()
    decoder.dateDecodingStrategy = .iso8601
    for runtime: Any? in [nil, "rocket", 42, NSNull()] {
        var json: [String: Any] = [
            "id": UUID().uuidString,
            "name": "legacy",
            "status": "active",
            "kind": "work",
            "createdAt": dateStr,
            "updatedAt": dateStr,
        ]
        if let runtime { json["agentRuntime"] = runtime }
        let data = try JSONSerialization.data(withJSONObject: json)
        let session = try decoder.decode(Session.self, from: data)
        #expect(session.agentRuntime == .terminal, "\(String(describing: runtime))")
        #expect(session.name == "legacy")
    }
}

// MARK: - SDK permission mode (crow#1618)

@Test func sessionRoundTripsAgentPermissionMode() throws {
    #expect(Session(name: "work").agentPermissionMode == nil)
    let session = Session(name: "sdk-one", agentRuntime: .sdk, agentPermissionMode: "plan")
    let data = try JSONEncoder().encode(session)
    let object = try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])
    #expect(object["agentPermissionMode"] as? String == "plan")
    #expect(try JSONDecoder().decode(Session.self, from: data).agentPermissionMode == "plan")
}

/// Rows written before the field existed, and a wrong-typed value, read as unset.
@Test func sessionDecodesMissingOrWrongTypedAgentPermissionModeAsNil() throws {
    let formatter = ISO8601DateFormatter()
    formatter.formatOptions = [.withInternetDateTime]
    let dateStr = formatter.string(from: Date())
    let decoder = JSONDecoder()
    decoder.dateDecodingStrategy = .iso8601
    for mode: Any? in [nil, 42, NSNull()] {
        var json: [String: Any] = [
            "id": UUID().uuidString, "name": "legacy", "status": "active", "kind": "work",
            "createdAt": dateStr, "updatedAt": dateStr,
        ]
        if let mode { json["agentPermissionMode"] = mode }
        let session = try decoder.decode(Session.self, from: JSONSerialization.data(withJSONObject: json))
        #expect(session.agentPermissionMode == nil, "\(String(describing: mode))")
        #expect(session.name == "legacy")
    }
}

// MARK: - Resume by id after a runtime switch (crow#1624)

@Test func sessionRoundTripsResumeByID() throws {
    #expect(Session(name: "work").resumeByID == false)
    let session = Session(name: "switched", resumeByID: true)
    let data = try JSONEncoder().encode(session)
    let object = try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])
    #expect(object["resumeByID"] as? Bool == true)
    #expect(try JSONDecoder().decode(Session.self, from: data).resumeByID == true)
}

/// Rows written before the field existed, and a wrong-typed value, read as false.
@Test func sessionDecodesMissingOrWrongTypedResumeByIDAsFalse() throws {
    let formatter = ISO8601DateFormatter()
    formatter.formatOptions = [.withInternetDateTime]
    let dateStr = formatter.string(from: Date())
    let decoder = JSONDecoder()
    decoder.dateDecodingStrategy = .iso8601
    for value: Any? in [nil, "yes", 7, NSNull()] {
        var json: [String: Any] = [
            "id": UUID().uuidString, "name": "legacy", "status": "active", "kind": "work",
            "createdAt": dateStr, "updatedAt": dateStr,
        ]
        if let value { json["resumeByID"] = value }
        let session = try decoder.decode(Session.self, from: JSONSerialization.data(withJSONObject: json))
        #expect(session.resumeByID == false, "\(String(describing: value))")
        #expect(session.name == "legacy")
    }
}

// MARK: - Ticket Badge Label (CROW-463)

@Test func ticketBadgeLabelGitHubUsesNumber() {
    let session = Session(
        name: "gh",
        ticketURL: "https://github.com/org/repo/issues/42",
        ticketNumber: 42,
        provider: .github
    )
    #expect(session.ticketBadgeLabel == "Issue #42")
}

@Test func ticketBadgeLabelJiraUsesKeyDespiteNilNumber() {
    // Regression for #463: Jira sessions carry a browse URL + title but a nil
    // ticketNumber, so the badge must derive the key from the URL.
    let session = Session(
        name: "max-monorepo-maxx-6859",
        ticketURL: "https://zitenote.atlassian.net/browse/MAXX-6859",
        ticketTitle: "MAXX-6859: fold secondary vendor email domains",
        ticketNumber: nil,
        provider: .jira
    )
    #expect(session.ticketBadgeLabel == "MAXX-6859")
}

@Test func ticketBadgeLabelFallsBackToIssueWhenOnlyURL() {
    let session = Session(name: "x", ticketURL: "https://example.test/thing")
    #expect(session.ticketBadgeLabel == "Issue")
}

@Test func ticketBadgeLabelNilWhenNoTicket() {
    #expect(Session(name: "none").ticketBadgeLabel == nil)
}

@Test func effectiveTicketURLPrefersSetTicket() {
    let session = Session(name: "s", ticketURL: "https://github.com/org/repo/issues/1")
    let links = [
        SessionLink(sessionID: session.id, label: "Issue #99",
                    url: "https://github.com/org/repo/issues/99", linkType: .ticket)
    ]
    #expect(session.effectiveTicketURL(from: links) == "https://github.com/org/repo/issues/1")
}

@Test func effectiveTicketURLFallsBackToTicketLink() {
    let session = Session(name: "s")
    let links = [
        SessionLink(sessionID: session.id, label: "PR",
                    url: "https://github.com/org/repo/pull/2", linkType: .pr),
        SessionLink(sessionID: session.id, label: "Issue #3296",
                    url: "https://github.com/corveil/corveil/issues/3296", linkType: .ticket),
    ]
    #expect(session.effectiveTicketURL(from: links) == "https://github.com/corveil/corveil/issues/3296")
}

@Test func effectiveTicketURLNilWithoutTicketURLOrLink() {
    let session = Session(name: "s")
    let links = [
        SessionLink(sessionID: session.id, label: "PR",
                    url: "https://github.com/org/repo/pull/2", linkType: .pr)
    ]
    #expect(session.effectiveTicketURL(from: links) == nil)
}

@Test func adoptTicketMetadataFromLinksFillsNilTicketURL() {
    var session = Session(name: "s")
    let links = [
        SessionLink(sessionID: session.id, label: "Issue #42",
                    url: "https://github.com/org/repo/issues/42", linkType: .ticket)
    ]
    let adopted = session.adoptTicketMetadataFromLinks(links)
    #expect(adopted)
    #expect(session.ticketURL == "https://github.com/org/repo/issues/42")
    #expect(session.provider == .github)
    #expect(session.ticketNumber == 42)
}

@Test func adoptTicketMetadataFromLinksDoesNotOverwriteSetTicket() {
    var session = Session(name: "s", ticketURL: "https://github.com/org/repo/issues/1", provider: .github)
    let links = [
        SessionLink(sessionID: session.id, label: "Issue #99",
                    url: "https://github.com/org/repo/issues/99", linkType: .ticket)
    ]
    let adopted = session.adoptTicketMetadataFromLinks(links)
    #expect(adopted == false)
    #expect(session.ticketURL == "https://github.com/org/repo/issues/1")
}

// MARK: - Enum Raw Values

@Test func sessionKindRawValues() {
    #expect(SessionKind.work.rawValue == "work")
    #expect(SessionKind.review.rawValue == "review")
    #expect(SessionKind.manager.rawValue == "manager")
}

@Test func sessionStatusRawValues() {
    #expect(SessionStatus.active.rawValue == "active")
    #expect(SessionStatus.paused.rawValue == "paused")
    #expect(SessionStatus.inReview.rawValue == "inReview")
    #expect(SessionStatus.completed.rawValue == "completed")
    #expect(SessionStatus.archived.rawValue == "archived")
}

@Test func providerRawValues() {
    #expect(Provider.github.rawValue == "github")
    #expect(Provider.gitlab.rawValue == "gitlab")
}

@Test func linkTypeRawValues() {
    #expect(LinkType.ticket.rawValue == "ticket")
    #expect(LinkType.pr.rawValue == "pr")
    #expect(LinkType.repo.rawValue == "repo")
    #expect(LinkType.custom.rawValue == "custom")
}

// MARK: - SessionTerminal

@Test func terminalDefaultValues() {
    let sessionID = UUID()
    let terminal = SessionTerminal(sessionID: sessionID, cwd: "/tmp")
    #expect(terminal.name == "Shell")
    #expect(terminal.isManaged == false)
    #expect(terminal.command == nil)
    #expect(terminal.sessionID == sessionID)
}

@Test func terminalBackwardCompatDecoding() throws {
    // JSON without isManaged field (simulating old data)
    let id = UUID()
    let sessionID = UUID()
    let date = Date()
    let encoder = JSONEncoder()
    encoder.dateEncodingStrategy = .secondsSince1970

    // Manually construct JSON without isManaged
    let json: [String: Any] = [
        "id": id.uuidString,
        "sessionID": sessionID.uuidString,
        "name": "Claude Code",
        "cwd": "/work",
        "createdAt": date.timeIntervalSince1970
    ]
    let data = try JSONSerialization.data(withJSONObject: json)

    let decoder = JSONDecoder()
    decoder.dateDecodingStrategy = .secondsSince1970
    let terminal = try decoder.decode(SessionTerminal.self, from: data)

    #expect(terminal.isManaged == false)
    #expect(terminal.name == "Claude Code")
    #expect(terminal.command == nil)
}

// MARK: - SessionWorktree

@Test func worktreeDefaultValues() {
    let sessionID = UUID()
    let wt = SessionWorktree(
        sessionID: sessionID, repoName: "crow", repoPath: "/repo",
        worktreePath: "/wt", branch: "feature/x"
    )
    #expect(wt.isPrimary == false)
    #expect(wt.sessionID == sessionID)
}

// MARK: - SessionLink

@Test func linkFieldVerification() {
    let sessionID = UUID()
    let link = SessionLink(sessionID: sessionID, label: "PR #1", url: "https://github.com/org/repo/pull/1", linkType: .pr)
    #expect(link.label == "PR #1")
    #expect(link.url == "https://github.com/org/repo/pull/1")
    #expect(link.linkType == .pr)
    #expect(link.sessionID == sessionID)
}
