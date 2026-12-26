import CrowCore
import CrowEngine
import CrowGit
import CrowIPC
import CrowPersistence
import CrowProvider
import Foundation
import Testing
@testable import CrowDaemon

/// `list-sessions` and `list-tickets` read the session/issue links from a
/// lookup built once per call, and format dates with shared formatters. The
/// replies must say what a scan per row and a formatter per date say, and must
/// follow the state from one call to the next.
@Suite struct BoardJoinReplyTests {
    @MainActor
    private func router(_ appState: AppState) -> CommandRouter {
        let store = JSONStore.temporary()
        return makeCommandRouter(
            appState: appState, store: store, git: GitManager(),
            devRoot: FileManager.default.temporaryDirectory
                .appendingPathComponent("crow-board-join-\(UUID().uuidString)").path,
            cockpit: nil,
            tracker: IssueTracker(appState: appState, providerManager: ProviderManager(), store: store))
    }

    private func rows(_ router: CommandRouter, _ method: String, _ key: String) async throws -> [[String: JSONValue]] {
        let response = await router.handle(request: JSONRPCRequest(id: 1, method: method))
        #expect(response.error == nil)
        return try #require(response.result?[key]?.arrayValue).compactMap(\.objectValue)
    }

    private func iso(_ date: Date?, fractional: Bool = false) -> JSONValue {
        guard let date else { return .null }
        let formatter = ISO8601DateFormatter()
        if fractional { formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds] }
        return .string(formatter.string(from: date))
    }

    @Test(arguments: 0..<60) @MainActor func repliesMatchAScanPerRow(seed: Int) async throws {
        let appState = AppState()
        SeededBoard.fill(appState, seed: UInt64(seed))
        let router = router(appState)

        let sessionRows = try await rows(router, "list-sessions", "sessions")
        #expect(sessionRows.count == appState.sessions.count)
        for (row, session) in zip(sessionRows, appState.sessions) {
            #expect(row["id"] == .string(session.id.uuidString))
            #expect(row["ticket_state"] == appState.assignedIssue(for: session).map { .string($0.state) } ?? .null)
            let labels = appState.labels(forSession: session).map { label in
                JSONValue.object(["name": .string(label.name), "color": label.color.map { .string($0) } ?? .null])
            }
            #expect(row["labels"] == (labels.isEmpty ? nil : .array(labels)))
            let hook = appState.existingHookState(for: session.id)
            #expect(row["last_prompt_at"] == iso(hook?.lastPromptAt, fractional: true))
            #expect(row["settled_at"] == iso(session.settledAt, fractional: true))
            #expect(row["snoozed_until"] == iso(session.snoozedUntil, fractional: true))
            #expect(row["attention_since"] == hook?.pendingNotification.map { iso($0.timestamp) })
            #expect(row["agent_conversations"]?.arrayValue?.map { $0.objectValue?["started_at"] }
                == session.agentConversations.map { iso($0.startedAt) })
        }

        let ticketRows = try await rows(router, "list-tickets", "issues")
        #expect(ticketRows.count == appState.filteredAssignedIssues.count)
        for (row, issue) in zip(ticketRows, appState.filteredAssignedIssues) {
            let linked = appState.linkedSession(for: issue)
            #expect(row["id"] == .string(issue.id))
            #expect(row["linked_session_id"] == linked.map { .string($0.id.uuidString) } ?? .null)
            #expect(row["linked_session_is_explore"] == linked.map { .bool($0.isExplore) } ?? .null)
            #expect(row["updated_at"] == iso(issue.updatedAt))
            #expect(row["created_at"] == iso(issue.createdAt))
        }
    }

    /// Nothing is kept between calls: each change shows on the next read.
    @Test @MainActor func repliesFollowTheState() async throws {
        let url = "https://github.com/acme/api/issues/1"
        func issue(_ state: String) -> AssignedIssue {
            AssignedIssue(id: "1", number: 1, title: "One", state: state, url: url, repo: "acme/api", provider: .github)
        }
        let appState = AppState()
        let session = Session(name: "one")
        appState.sessions = [session]
        appState.assignedIssues = [issue("open")]
        let router = router(appState)
        func check(state: JSONValue, linked: JSONValue, _ step: Comment) async throws {
            let sessionRow = try await rows(router, "list-sessions", "sessions").first
            let ticketRow = try await rows(router, "list-tickets", "issues").first
            #expect(sessionRow?["ticket_state"] == state, step)
            #expect(ticketRow?["linked_session_id"] == linked, step)
        }
        let linked = JSONValue.string(session.id.uuidString)

        try await check(state: .null, linked: .null, "no ticket")
        appState.links[session.id] = [
            SessionLink(sessionID: session.id, label: "Issue", url: url, linkType: .ticket),
        ]
        try await check(state: .string("open"), linked: linked, "ticket link added")
        appState.assignedIssues[0].state = "closed"
        try await check(state: .string("closed"), linked: linked, "issue changed in place")
        appState.sessions[0].status = .completed
        try await check(state: .string("closed"), linked: .null, "session completed")
        appState.sessions[0].status = .active
        appState.links[session.id] = nil
        try await check(state: .null, linked: .null, "ticket link removed")
        appState.sessions[0].ticketURL = url
        try await check(state: .string("closed"), linked: linked, "ticket set")
    }
}
