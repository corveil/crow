import Foundation
import Testing
import CrowCore
import CrowPersistence
import CrowIPC
@testable import CrowEngine

/// CROW-1220: `add-link --type pr` must not stack extras. Automation uses
/// `links.first(where: { $0.linkType == .pr })` (#946).
@Suite("add-link idempotency")
@MainActor
struct EngineLinkRPCTests {
    private func harness(config: AppConfig? = nil) throws -> (CommandRouter, AppState, JSONStore, UUID) {
        let tmp = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("crow-add-link-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: tmp, withIntermediateDirectories: true)
        let appState = AppState()
        let store = JSONStore(directory: tmp)
        let service = SessionService(store: store, appState: appState, hostBridge: NoopHostBridge())
        let session = Session(name: "link-idempotency")
        appState.sessions.append(session)
        let ctx = EngineContext(
            appState: appState,
            store: store,
            sessionService: service,
            issueTracker: nil,
            telemetryPort: nil,
            devRoot: tmp.path,
            hostBridge: NoopHostBridge(),
            loadConfig: { [path = tmp.path] in config.map { (path, $0) } },
            applyConfig: { _ in nil }
        )
        return (makeEngineRouter(ctx), appState, store, session.id)
    }

    private func add(
        _ router: CommandRouter,
        sessionID: UUID,
        label: String,
        url: String,
        type: String
    ) async -> JSONRPCResponse {
        await router.handle(request: JSONRPCRequest(
            id: 1, method: "add-link",
            params: [
                "session_id": .string(sessionID.uuidString),
                "label": .string(label),
                "url": .string(url),
                "type": .string(type),
            ]))
    }

    @Test("first PR link is stored")
    func firstPRIsStored() async throws {
        let (router, appState, _, sessionID) = try harness()
        let url = "https://github.com/corveil/crow/pull/1220"
        let response = await add(router, sessionID: sessionID, label: "PR #1220", url: url, type: "pr")
        #expect(response.error == nil)
        #expect(response.result?["skipped"] == .bool(false))
        let id = try #require(response.result?["link_id"]?.stringValue)
        #expect(UUID(uuidString: id) != nil)
        let links = appState.links(for: sessionID)
        #expect(links.count == 1)
        #expect(links[0].linkType == .pr)
        #expect(links[0].url == url)
    }

    @Test("same PR URL is skipped")
    func duplicateURLIsSkipped() async throws {
        let (router, appState, _, sessionID) = try harness()
        let url = "https://github.com/corveil/crow/pull/1220"
        let first = await add(router, sessionID: sessionID, label: "PR #1220", url: url, type: "pr")
        let firstID = try #require(first.result?["link_id"]?.stringValue)
        let second = await add(router, sessionID: sessionID, label: "PR #1220 again", url: url, type: "pr")
        #expect(second.error == nil)
        #expect(second.result?["skipped"] == .bool(true))
        #expect(second.result?["link_id"]?.stringValue == firstID)
        #expect(appState.links(for: sessionID).count == 1)
    }

    @Test("a second PR URL is skipped when a .pr already exists")
    func secondPRTypeIsSkipped() async throws {
        let (router, appState, _, sessionID) = try harness()
        let first = await add(
            router, sessionID: sessionID, label: "PR #1",
            url: "https://github.com/corveil/crow/pull/1", type: "pr")
        let firstID = try #require(first.result?["link_id"]?.stringValue)
        let second = await add(
            router, sessionID: sessionID, label: "PR #2",
            url: "https://github.com/corveil/crow/pull/2", type: "pr")
        #expect(second.result?["skipped"] == .bool(true))
        #expect(second.result?["link_id"]?.stringValue == firstID)
        #expect(appState.links(for: sessionID).count == 1)
        #expect(appState.links(for: sessionID)[0].url == "https://github.com/corveil/crow/pull/1")
        // With the threads.children trial off (no config here), the skip is
        // as it was: no reason, no hint, nothing recorded (crow#1833).
        #expect(second.result?["reason"] == nil)
        #expect(second.result?["hint"] == nil)
        #expect(appState.sessions.first?.prLinkSkips == [])
    }

    // MARK: - Second PRs (crow#1833)

    private static func childrenOn() -> AppConfig {
        var config = AppConfig()
        try! ExperimentFlags.startTrial(.threadsChildren, now: Date(), in: &config)
        return config
    }

    @Test("with threads.children on, a second PR's skip says why and what to do, and is recorded")
    func secondPRSkipExplains() async throws {
        let (router, appState, store, sessionID) = try harness(config: Self.childrenOn())
        // The harness's session is in memory only; store it too, as crowd's are.
        store.mutate { $0.sessions = appState.sessions }
        let own = "https://github.com/corveil/crow/pull/1"
        let second = "https://github.com/corveil/infra/pull/2"
        let first = await add(router, sessionID: sessionID, label: "PR #1", url: own, type: "pr")
        let firstID = try #require(first.result?["link_id"]?.stringValue)
        let skip = await add(router, sessionID: sessionID, label: "PR #2", url: second, type: "pr")
        #expect(skip.error == nil)
        #expect(skip.result?["skipped"] == .bool(true))
        #expect(skip.result?["link_id"]?.stringValue == firstID)
        #expect(skip.result?["reason"] == .string("session_has_pr"))
        #expect(skip.result?["session_pr_url"] == .string(own))
        let hint = try #require(skip.result?["hint"]?.stringValue)
        #expect(hint.contains("One session, one PR"))
        #expect(hint.contains("crow spawn-child --pr \(second)"))
        // The one block an agent can clear itself: its own primary worktree.
        #expect(hint.contains("primary worktree") && hint.contains("switch that worktree back"))
        // Nothing linked; the URL is recorded for the PR-link pass, in
        // memory and in the store.
        #expect(appState.links(for: sessionID).map(\.url) == [own])
        #expect(appState.sessions.first?.prLinkSkips == [second])
        #expect(store.data.sessions.first(where: { $0.id == sessionID })?.prLinkSkips == [second])
        // Again: still one entry.
        _ = await add(router, sessionID: sessionID, label: "PR #2", url: second, type: "pr")
        #expect(appState.sessions.first?.prLinkSkips == [second])
    }

    @Test("with threads.children on, re-running with the session's own PR is the plain skip")
    func ownPRRerunHasNoHint() async throws {
        let (router, appState, _, sessionID) = try harness(config: Self.childrenOn())
        let own = "https://github.com/corveil/crow/pull/1"
        _ = await add(router, sessionID: sessionID, label: "PR #1", url: own, type: "pr")
        for url in [own, "https://github.com/Corveil/Crow/pull/1/files"] {
            let again = await add(router, sessionID: sessionID, label: "PR #1", url: url, type: "pr")
            #expect(again.result?["skipped"] == .bool(true))
            #expect(again.result?["reason"] == nil, "\(url)")
            #expect(again.result?["hint"] == nil, "\(url)")
        }
        #expect(appState.sessions.first?.prLinkSkips == [])
    }

    @Test("with threads.children on, a first PR still links, and other link types are untouched")
    func firstPRAndCustomLinksUnchanged() async throws {
        let (router, appState, _, sessionID) = try harness(config: Self.childrenOn())
        let first = await add(
            router, sessionID: sessionID, label: "PR #1", url: "https://github.com/corveil/crow/pull/1", type: "pr")
        #expect(first.result?["skipped"] == .bool(false))
        let custom = await add(
            router, sessionID: sessionID, label: "Infra PR", url: "https://github.com/corveil/infra/pull/2",
            type: "custom")
        #expect(custom.result?["skipped"] == .bool(false))
        #expect(custom.result?["reason"] == nil)
        #expect(appState.links(for: sessionID).count == 2)
        #expect(appState.sessions.first?.prLinkSkips == [])
    }

    /// `spawn-child` takes only GitHub PRs, so a GitLab merge request is
    /// never sent there: its hint keeps `custom` as the way to record it.
    @Test("with threads.children on, a second GitLab MR skips with a custom-link hint and isn't recorded")
    func secondGitLabMRIsNotSentToSpawnChild() async throws {
        let (router, appState, _, sessionID) = try harness(config: Self.childrenOn())
        let own = "https://gitlab.com/acme/app/-/merge_requests/1"
        let second = "https://gitlab.com/acme/infra/-/merge_requests/2"
        _ = await add(router, sessionID: sessionID, label: "MR !1", url: own, type: "pr")
        let skip = await add(router, sessionID: sessionID, label: "MR !2", url: second, type: "pr")
        #expect(skip.result?["skipped"] == .bool(true))
        #expect(skip.result?["reason"] == .string("session_has_pr"))
        let hint = try #require(skip.result?["hint"]?.stringValue)
        #expect(!hint.contains("spawn-child --pr"))
        #expect(hint.contains("crow add-link --type custom"))
        #expect(appState.sessions.first?.prLinkSkips == [])
        // A GitHub second PR on a GitLab session is still sent to spawn-child.
        let github = await add(
            router, sessionID: sessionID, label: "PR #3", url: "https://github.com/acme/infra/pull/3", type: "pr")
        #expect(github.result?["hint"]?.stringValue?.contains("crow spawn-child --pr") == true)
        #expect(appState.sessions.first?.prLinkSkips == ["https://github.com/acme/infra/pull/3"])
        // The session's own MR is the plain skip.
        let again = await add(router, sessionID: sessionID, label: "MR !1", url: own, type: "pr")
        #expect(again.result?["reason"] == nil && again.result?["hint"] == nil)
    }

    @Test("non-PR links with distinct URLs still append")
    func customLinksAreNotCollapsed() async throws {
        let (router, appState, _, sessionID) = try harness()
        let a = await add(
            router, sessionID: sessionID, label: "Docs",
            url: "https://example.com/a", type: "custom")
        let b = await add(
            router, sessionID: sessionID, label: "Other",
            url: "https://example.com/b", type: "custom")
        #expect(a.result?["skipped"] == .bool(false))
        #expect(b.result?["skipped"] == .bool(false))
        #expect(appState.links(for: sessionID).count == 2)
    }

    @Test("duplicate URL of any type is skipped")
    func duplicateCustomURLIsSkipped() async throws {
        let (router, appState, _, sessionID) = try harness()
        let url = "https://example.com/same"
        let first = await add(router, sessionID: sessionID, label: "A", url: url, type: "custom")
        let firstID = try #require(first.result?["link_id"]?.stringValue)
        let second = await add(router, sessionID: sessionID, label: "B", url: url, type: "ticket")
        #expect(second.result?["skipped"] == .bool(true))
        #expect(second.result?["link_id"]?.stringValue == firstID)
        #expect(appState.links(for: sessionID).count == 1)
    }

    @Test("ticket link fills ticketURL when set-ticket never ran")
    func ticketLinkFillsTicketURL() async throws {
        let (router, appState, store, sessionID) = try harness()
        store.mutate { $0.sessions = appState.sessions }
        let url = "https://github.com/corveil/corveil/issues/3296"
        let response = await add(
            router, sessionID: sessionID, label: "Issue #3296", url: url, type: "ticket")
        #expect(response.error == nil)
        #expect(response.result?["skipped"] == .bool(false))
        let session = try #require(appState.sessions.first(where: { $0.id == sessionID }))
        #expect(session.ticketURL == url)
        #expect(session.provider == .github)
        #expect(session.ticketNumber == 3296)
        let persisted = store.data.sessions.first(where: { $0.id == sessionID })
        #expect(persisted?.ticketURL == url)
        #expect(persisted?.provider == .github)
        #expect(persisted?.ticketNumber == 3296)
    }

    @Test("ticket link does not overwrite an existing ticketURL")
    func ticketLinkDoesNotClobberSetTicket() async throws {
        let (router, appState, _, sessionID) = try harness()
        let idx = try #require(appState.sessions.firstIndex(where: { $0.id == sessionID }))
        appState.sessions[idx].ticketURL = "https://github.com/corveil/crow/issues/1244"
        appState.sessions[idx].provider = .github
        appState.sessions[idx].ticketNumber = 1244
        let response = await add(
            router, sessionID: sessionID, label: "Issue #1",
            url: "https://github.com/org/repo/issues/1", type: "ticket")
        #expect(response.result?["skipped"] == .bool(false))
        let session = try #require(appState.sessions.first(where: { $0.id == sessionID }))
        #expect(session.ticketURL == "https://github.com/corveil/crow/issues/1244")
        #expect(session.ticketNumber == 1244)
    }

    @Test("re-adding an existing ticket link still heals a missing ticketURL")
    func skippedTicketLinkHealsTicketURL() async throws {
        let (router, appState, _, sessionID) = try harness()
        let url = "https://github.com/corveil/corveil/issues/3296"
        _ = await add(router, sessionID: sessionID, label: "Issue #3296", url: url, type: "ticket")
        // Simulate a pre-heal store: link exists, ticketURL was never written.
        if let idx = appState.sessions.firstIndex(where: { $0.id == sessionID }) {
            appState.sessions[idx].ticketURL = nil
            appState.sessions[idx].provider = nil
            appState.sessions[idx].ticketNumber = nil
        }
        let second = await add(
            router, sessionID: sessionID, label: "Issue #3296", url: url, type: "ticket")
        #expect(second.result?["skipped"] == .bool(true))
        let session = try #require(appState.sessions.first(where: { $0.id == sessionID }))
        #expect(session.ticketURL == url)
        #expect(session.provider == .github)
        #expect(session.ticketNumber == 3296)
    }
}
